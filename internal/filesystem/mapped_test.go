// SPDX-License-Identifier: GPL-2.0-or-later

package filesystem

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// The test process serves its own mounts, so two things can hang it:
//   - A page fault on a mapping of the mount waits for the FUSE server, but it
//     is no system call, so the thread keeps its P.
//   - fork and exec: the thread waits for the exec of the child with its P,
//     and the exec closes each inherited file of the mount, which sends FLUSH.
//
// With GOMAXPROCS=1, or when the garbage collector stops the world, the
// server cannot answer. So a mapper child process, started before the mount,
// touches mapped memory, and no process starts while a file of a mount is open.
const (
	mapperChildEnv = "EZIO_FUSE_TEST_MAPPER_CHILD"
	mapperTimeout  = 30 * time.Second
)

func TestMain(m *testing.M) {
	if os.Getenv(mapperChildEnv) != "" {
		os.Exit(runMapper())
	}
	os.Exit(m.Run())
}

// mapRequest asks the mapper to map Size bytes of Path shared and
// read-write, copy Payload into the mapping, run msync if Msync is set, then
// unmap and close the file.
type mapRequest struct {
	Path    string
	Size    int
	Payload []byte
	Msync   bool
}

// mapReply is the answer of the mapper. Error is a failure that ends the
// request early; Msync and Close are the msync and close errors.
type mapReply struct {
	// Before is the mapped content before the payload was copied in.
	Before []byte
	Msync  string
	Close  string
	Error  string
}

// runMapper answers one mapRequest from stdin after the other, until stdin
// ends.
func runMapper() int {
	decoder := json.NewDecoder(os.Stdin)
	encoder := json.NewEncoder(os.Stdout)
	for {
		var request mapRequest
		if err := decoder.Decode(&request); err == io.EOF {
			return 0
		} else if err != nil {
			_, _ = fmt.Fprintf(os.Stderr, "mapper: read request: %v\n", err)
			return 1
		}
		if err := encoder.Encode(mapFile(request)); err != nil {
			_, _ = fmt.Fprintf(os.Stderr, "mapper: write reply: %v\n", err)
			return 1
		}
	}
}

func mapFile(request mapRequest) mapReply {
	f, err := os.OpenFile(request.Path, os.O_RDWR, 0)
	if err != nil {
		return mapReply{Error: fmt.Sprintf("open: %v", err)}
	}
	mem, err := unix.Mmap(int(f.Fd()), 0, request.Size, unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
	if err != nil {
		_ = f.Close()
		return mapReply{Error: fmt.Sprintf("mmap: %v", err)}
	}
	reply := mapReply{Before: append([]byte(nil), mem...)}
	copy(mem, request.Payload)
	if request.Msync {
		if err := unix.Msync(mem, unix.MS_SYNC); err != nil {
			reply.Msync = err.Error()
		}
	}
	if err := unix.Munmap(mem); err != nil {
		reply.Error = fmt.Sprintf("munmap: %v", err)
	}
	// close sends FLUSH; the kernel writes the dirty pages back before it.
	if err := f.Close(); err != nil {
		reply.Close = err.Error()
	}
	return reply
}

// mapper is a running mapper child process.
type mapper struct {
	stdin   io.WriteCloser
	encoder *json.Encoder
	replies <-chan mapReply
	process *os.Process
	stderr  *strings.Builder
}

// startMapper starts the mapper child. Call it before the mount of the test:
// no process may start while the test process has a file of a mount open.
func startMapper(t *testing.T) *mapper {
	t.Helper()
	if open := openMountFiles(t); len(open) > 0 {
		t.Fatalf("a file of a mount is open, so a child process could hang the test: %v", open)
	}
	cmd := exec.Command(os.Args[0])
	cmd.Env = append(os.Environ(), mapperChildEnv+"=1")
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	stderr := &strings.Builder{}
	cmd.Stderr = stderr
	if err := cmd.Start(); err != nil {
		t.Fatalf("start the mapper: %v", err)
	}
	replies := make(chan mapReply)
	go func() {
		defer close(replies)
		decoder := json.NewDecoder(stdout)
		for {
			var reply mapReply
			if decoder.Decode(&reply) != nil {
				return
			}
			replies <- reply
		}
	}()
	m := &mapper{stdin: stdin, encoder: json.NewEncoder(stdin), replies: replies, process: cmd.Process, stderr: stderr}
	t.Cleanup(func() {
		_ = stdin.Close()
		done := make(chan error, 1)
		go func() { done <- cmd.Wait() }()
		select {
		case err := <-done:
			if err != nil {
				t.Errorf("mapper exit: %v: %s", err, stderr.String())
			}
		case <-time.After(mapperTimeout):
			_ = cmd.Process.Kill()
			t.Errorf("the mapper did not exit within %v", mapperTimeout)
		}
	})
	return m
}

// mapAndWrite sends request to the mapper and returns its reply. A failure
// other than of msync or close fails the test.
func (m *mapper) mapAndWrite(t *testing.T, request mapRequest) mapReply {
	t.Helper()
	if err := m.encoder.Encode(request); err != nil {
		t.Fatalf("send to the mapper: %v", err)
	}
	select {
	case reply, ok := <-m.replies:
		if !ok {
			t.Fatalf("the mapper ended: %s", m.stderr.String())
		}
		if reply.Error != "" {
			t.Fatalf("mapper, %s: %s", request.Path, reply.Error)
		}
		if len(reply.Before) != request.Size {
			t.Fatalf("mapper reported %d bytes of %s, want %d", len(reply.Before), request.Path, request.Size)
		}
		return reply
	case <-time.After(mapperTimeout):
		_ = m.process.Kill()
		t.Fatalf("the mapper did not answer for %s within %v", request.Path, mapperTimeout)
		return mapReply{}
	}
}

// activeMounts holds the directories of the mounts of this process.
var activeMounts sync.Map

// openMountFiles returns the open file descriptors and the working directory
// of this process that point into a mount of this process. It reads only the
// links in /proc/self, and never opens or stats their targets.
func openMountFiles(t *testing.T) []string {
	t.Helper()
	entries, err := os.ReadDir("/proc/self/fd")
	if err != nil {
		t.Fatalf("list open files: %v", err)
	}
	links := make([]string, 0, 1+len(entries))
	links = append(links, "/proc/self/cwd")
	for _, entry := range entries {
		links = append(links, filepath.Join("/proc/self/fd", entry.Name()))
	}
	var open []string
	for _, link := range links {
		target, err := os.Readlink(link)
		if err != nil {
			// The descriptor of the directory listing is closed by now.
			continue
		}
		activeMounts.Range(func(key, _ any) bool {
			dir := key.(string)
			if target == dir || strings.HasPrefix(target, dir+"/") {
				open = append(open, link+" -> "+target)
			}
			return true
		})
	}
	return open
}
