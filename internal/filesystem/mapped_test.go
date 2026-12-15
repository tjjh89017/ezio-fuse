// SPDX-License-Identifier: GPL-2.0-or-later

package filesystem

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// A page fault on a mapping of the mount waits for the FUSE server, but it is
// no system call, so the thread keeps its P. A garbage collection that stops
// the world then waits for that thread, and the server cannot answer: the
// process hangs. So only a child process touches mapped memory of the mount.
const (
	mappedChildEnv = "EZIO_FUSE_TEST_MAPPED_CHILD"
	mappedPathEnv  = "EZIO_FUSE_TEST_MAPPED_PATH"
	mappedSizeEnv  = "EZIO_FUSE_TEST_MAPPED_SIZE"
	mappedMsyncEnv = "EZIO_FUSE_TEST_MAPPED_MSYNC"
	mappedTimeout  = 30 * time.Second
	// exitReported means msync or close failed; stderr has the errors.
	exitReported     = 3
	exitChildFailure = 1
)

func TestMain(m *testing.M) {
	if os.Getenv(mappedChildEnv) != "" {
		os.Exit(runMappedChild())
	}
	os.Exit(m.Run())
}

// runMappedChild maps the file shared and read-write, writes the mapped
// bytes to stdout, copies stdin into the mapping, runs msync if asked, then
// unmaps and closes the file. A failed msync or close is written to stderr
// as "msync: ..." or "close: ...", and exits with exitReported.
func runMappedChild() int {
	fail := func(format string, args ...any) int {
		_, _ = fmt.Fprintf(os.Stderr, format+"\n", args...)
		return exitChildFailure
	}
	path := os.Getenv(mappedPathEnv)
	size, err := strconv.Atoi(os.Getenv(mappedSizeEnv))
	if err != nil {
		return fail("size: %v", err)
	}
	payload, err := io.ReadAll(os.Stdin)
	if err != nil {
		return fail("read payload: %v", err)
	}
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return fail("open: %v", err)
	}
	mem, err := unix.Mmap(int(f.Fd()), 0, size, unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
	if err != nil {
		return fail("mmap: %v", err)
	}
	if _, err := os.Stdout.Write(mem); err != nil {
		return fail("write the mapped bytes: %v", err)
	}
	copy(mem, payload)
	code := 0
	if os.Getenv(mappedMsyncEnv) != "" {
		if err := unix.Msync(mem, unix.MS_SYNC); err != nil {
			_, _ = fmt.Fprintf(os.Stderr, "msync: %v\n", err)
			code = exitReported
		}
	}
	if err := unix.Munmap(mem); err != nil {
		return fail("munmap: %v", err)
	}
	// close sends FLUSH; the kernel writes the dirty pages back before it.
	if err := f.Close(); err != nil {
		_, _ = fmt.Fprintf(os.Stderr, "close: %v\n", err)
		code = exitReported
	}
	return code
}

// mapResult is what the child process reports.
type mapResult struct {
	// before is the mapped content before the payload was copied in.
	before []byte
	// msyncErr and closeErr are the error texts, or "" for success. msyncErr
	// is also "" when msync did not run.
	msyncErr string
	closeErr string
}

// mapAndWrite runs runMappedChild on the mount file name in a child process.
// A failure other than of msync or close fails the test.
func (m *mounted) mapAndWrite(t *testing.T, name string, size int, payload []byte, msync bool) mapResult {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), mappedTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0])
	cmd.Env = append(os.Environ(),
		mappedChildEnv+"=1",
		mappedPathEnv+"="+m.path(name),
		mappedSizeEnv+"="+strconv.Itoa(size),
	)
	if msync {
		cmd.Env = append(cmd.Env, mappedMsyncEnv+"=1")
	}
	cmd.Stdin = bytes.NewReader(payload)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	if ctx.Err() != nil {
		t.Fatalf("the mmap child process of %s did not end within %v: %s", name, mappedTimeout, stderr.String())
	}
	result := mapResult{before: stdout.Bytes()}
	exitErr, isExit := errors.AsType[*exec.ExitError](err)
	switch {
	case err == nil:
	case isExit && exitErr.ExitCode() == exitReported:
		for line := range strings.Lines(stderr.String()) {
			if text, ok := strings.CutPrefix(line, "msync: "); ok {
				result.msyncErr = strings.TrimSpace(text)
			}
			if text, ok := strings.CutPrefix(line, "close: "); ok {
				result.closeErr = strings.TrimSpace(text)
			}
		}
	default:
		t.Fatalf("mmap child process of %s: %v: %s", name, err, stderr.String())
	}
	if len(result.before) != size {
		t.Fatalf("mmap child process of %s reported %d bytes, want %d", name, len(result.before), size)
	}
	return result
}
