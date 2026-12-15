// SPDX-License-Identifier: GPL-2.0-or-later

package filesystem

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"unsafe"

	"golang.org/x/sys/unix"
)

// mounted is a filesystem mounted on a temporary directory, with a regular
// file as the device.
type mounted struct {
	dir        string
	backing    string
	data       []byte
	filesystem *FS
}

// requireFuse skips the test when /dev/fuse cannot be opened. With CI set,
// the test fails instead, so that CI never skips the mounted tests.
func requireFuse(t *testing.T) {
	t.Helper()
	f, err := os.OpenFile("/dev/fuse", os.O_RDWR, 0)
	if err != nil {
		if os.Getenv("CI") != "" {
			t.Fatalf("open /dev/fuse: %v", err)
		}
		t.Skipf("open /dev/fuse: %v", err)
	}
	_ = f.Close()
}

func mount(t *testing.T, readOnly bool) *mounted {
	t.Helper()
	return mountAt(t, readOnly, 0)
}

// mountAt mounts the backing file served from byte base.
func mountAt(t *testing.T, readOnly bool, base int64) *mounted {
	t.Helper()
	requireFuse(t)
	filesystem, backing, data := newTestFSAt(t, readOnly, base)
	// /proc/self/fd shows resolved paths.
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	server, err := filesystem.Mount(dir)
	if err != nil {
		t.Fatalf("Mount() error = %v", err)
	}
	activeMounts.Store(dir, struct{}{})
	t.Cleanup(func() {
		defer activeMounts.Delete(dir)
		// go-fuse can start fusermount3 to unmount. With a file of the mount
		// open, that start can hang the process, so detach the mount instead.
		if open := openMountFiles(t); len(open) > 0 {
			t.Errorf("files of the mount are still open at unmount: %v", open)
			if err := unix.Unmount(dir, unix.MNT_DETACH); err != nil {
				t.Errorf("detach the mount: %v", err)
			}
			return
		}
		if err := server.Unmount(); err != nil {
			t.Errorf("Unmount() error = %v", err)
		}
	})
	return &mounted{dir: dir, backing: backing, data: data, filesystem: filesystem}
}

func (m *mounted) path(name string) string {
	return filepath.Join(m.dir, name)
}

// open opens name in the mount and closes it when the test ends. An open
// handle after t.Fatal would make the unmount fail with EBUSY.
func (m *mounted) open(t *testing.T, name string, flag int, perm os.FileMode) *os.File {
	t.Helper()
	f, err := os.OpenFile(m.path(name), flag, perm)
	if err != nil {
		t.Fatalf("open %s: %v", name, err)
	}
	t.Cleanup(func() { _ = f.Close() })
	return f
}

// create creates the file name on a read-write mount and sets its size.
func (m *mounted) create(t *testing.T, name string, size int64) {
	t.Helper()
	f, err := os.OpenFile(m.path(name), os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		t.Fatalf("create %s: %v", name, err)
	}
	defer func() { _ = f.Close() }()
	if err := f.Truncate(size); err != nil {
		t.Fatalf("truncate %s: %v", name, err)
	}
}

// sizeLimit is the size of a file at off that ends at the device end.
func sizeLimit(off int64) int64 {
	return testDevSize - off
}

// checkBacking compares the device with want, and names the first byte that
// differs.
func (m *mounted) checkBacking(t *testing.T, want []byte) {
	t.Helper()
	got := readBacking(t, m.backing)
	if len(got) != len(want) {
		t.Fatalf("device size = %d, want %d", len(got), len(want))
	}
	for i := range got {
		if got[i] != want[i] {
			t.Fatalf("device byte %#x = %#x, want %#x", i, got[i], want[i])
		}
	}
}

func stat(t *testing.T, path string) *syscall.Stat_t {
	t.Helper()
	var st syscall.Stat_t
	if err := syscall.Stat(path, &st); err != nil {
		t.Fatalf("stat %s: %v", path, err)
	}
	return &st
}

func TestMountedRandomReads(t *testing.T) {
	m := mount(t, true)
	random := rand.New(rand.NewPCG(7, 11))
	formats := []string{"%x", "%X", "%016x", "%032x"}
	for range 300 {
		off := random.Int64N(testDevSize)
		name := fmt.Sprintf(formats[random.IntN(len(formats))], off)
		limit := testDevSize - off
		at := random.Int64N(limit + 1)
		length := random.IntN(300_000) + 1

		f, err := os.Open(m.path(name))
		if err != nil {
			t.Fatalf("open %s: %v", name, err)
		}
		buf := make([]byte, length)
		n, err := f.ReadAt(buf, at)
		_ = f.Close()
		if err != nil && !errors.Is(err, io.EOF) {
			t.Fatalf("read %s at %d: %v", name, at, err)
		}
		end := min(off+at+int64(length), testDevSize)
		want := m.data[off+at : end]
		if n != len(want) || sha256.Sum256(buf[:n]) != sha256.Sum256(want) {
			t.Fatalf("read %s at %d len %d: got %d bytes, want %d bytes, checksum differs", name, at, length, n, len(want))
		}
	}
}

func TestMountedAliases(t *testing.T) {
	m := mount(t, true)
	groups := [][]string{
		{"0", "00", "0000000000000000", "000000000000000000000000000000000"},
		{"1a", "1A", "001a", "000000000000001A"},
		{"1004d1", "1004D1", "0000000001004d1"},
	}
	root := stat(t, m.dir).Ino
	seen := map[uint64]string{}
	for _, group := range groups {
		inode := stat(t, m.path(group[0])).Ino
		if inode == 0 || inode == root {
			t.Errorf("%s: inode %d collides with 0 or the root inode", group[0], inode)
		}
		if other, ok := seen[inode]; ok {
			t.Errorf("%s and %s have the same inode %d", group[0], other, inode)
		}
		seen[inode] = group[0]
		for _, alias := range group[1:] {
			if got := stat(t, m.path(alias)).Ino; got != inode {
				t.Errorf("inode of %s = %d, want %d as for %s", alias, got, inode, group[0])
			}
		}
	}
}

func TestMountedLookupErrors(t *testing.T) {
	m := mount(t, false)
	tests := []struct {
		name string
		want syscall.Errno
	}{
		{name: "zz", want: syscall.ENOENT},
		{name: "0", want: syscall.ENOENT},
		{name: "1000", want: syscall.ENOENT},
		{name: "0x10", want: syscall.ENOENT},
		{name: "-1", want: syscall.ENOENT},
		{name: "10.bin", want: syscall.ENOENT},
		{name: ".parts", want: syscall.ENOENT},
		{name: "1004d2", want: syscall.ENXIO},
		{name: "7fffffffffffffff", want: syscall.ENXIO},
		{name: "8000000000000000", want: syscall.ENXIO},
		{name: "1" + fmt.Sprintf("%040d", 0), want: syscall.ENXIO},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var st syscall.Stat_t
			if err := syscall.Stat(m.path(tt.name), &st); !errors.Is(err, tt.want) {
				t.Errorf("stat = %v, want %v", err, tt.want)
			}
		})
	}

	createTests := []struct {
		name string
		want syscall.Errno
	}{
		{name: "zz", want: syscall.EINVAL},
		{name: "abc.part", want: syscall.EINVAL},
		{name: "1004d2", want: syscall.ENXIO},
	}
	for _, tt := range createTests {
		t.Run("create "+tt.name, func(t *testing.T) {
			f, err := os.OpenFile(m.path(tt.name), os.O_CREATE|os.O_WRONLY, 0o644)
			if err == nil {
				_ = f.Close()
			}
			if !errors.Is(err, tt.want) {
				t.Errorf("create = %v, want %v", err, tt.want)
			}
		})
	}

	f, err := os.OpenFile(m.path("10"), os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		t.Fatalf("O_CREAT on a valid name: %v", err)
	}
	_ = f.Close()
	if size := stat(t, m.path("10")).Size; size != 0 {
		t.Errorf("size after O_CREAT = %d, want 0", size)
	}
	m.checkBacking(t, m.data)
}

func TestMountedInitialSize(t *testing.T) {
	m := mount(t, true)
	for _, off := range []int64{0, 1, 0x1000, testDevSize - 1} {
		if size := stat(t, m.path(fmt.Sprintf("%x", off))).Size; size != testDevSize-off {
			t.Errorf("size of %x = %d, want %d", off, size, testDevSize-off)
		}
	}
}

func TestMountedOTrunc(t *testing.T) {
	m := mount(t, false)
	const off = 0x1000
	m.create(t, "1000", sizeLimit(off))
	f := m.open(t, "1000", os.O_WRONLY|os.O_TRUNC, 0)
	info, err := f.Stat()
	if err != nil || info.Size() != 0 {
		t.Fatalf("size after O_TRUNC = %v, %v, want 0", info.Size(), err)
	}
	payload := bytes.Repeat([]byte("ezio"), 1250)
	if _, err := f.Write(payload); err != nil {
		t.Fatalf("write: %v", err)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	got, err := os.ReadFile(m.path("1000"))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, payload) {
		t.Errorf("read back %d bytes, want the %d written bytes", len(got), len(payload))
	}
	want := bytes.Clone(m.data)
	copy(want[off:], payload)
	m.checkBacking(t, want)
}

func TestMountedTruncate(t *testing.T) {
	m := mount(t, false)
	const off = 0x2000
	path := m.path("2000")
	limit := sizeLimit(off)
	m.create(t, "2000", limit)
	tests := []struct {
		name string
		size int64
		want error
	}{
		{name: "shrink", size: 100},
		{name: "zero", size: 0},
		{name: "regrow", size: 7000},
		{name: "device end", size: limit},
		{name: "past device end", size: limit + 1, want: syscall.EFBIG},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			before := stat(t, path).Size
			err := os.Truncate(path, tt.size)
			if !errors.Is(err, tt.want) {
				t.Fatalf("truncate = %v, want %v", err, tt.want)
			}
			wantSize := tt.size
			if tt.want != nil {
				wantSize = before
			}
			if size := stat(t, path).Size; size != wantSize {
				t.Errorf("size = %d, want %d", size, wantSize)
			}
			got, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(got, m.data[off:off+wantSize]) {
				t.Errorf("read %d bytes, want the %d device bytes", len(got), wantSize)
			}
			m.checkBacking(t, m.data)
		})
	}

	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	if err := f.Truncate(42); err != nil {
		t.Fatalf("ftruncate: %v", err)
	}
	if err := f.Truncate(limit + 1); !errors.Is(err, syscall.EFBIG) {
		t.Fatalf("ftruncate past device end = %v, want EFBIG", err)
	}
	if size := stat(t, path).Size; size != 42 {
		t.Errorf("size after ftruncate = %d, want 42", size)
	}
}

func TestMountedSizeAfterForget(t *testing.T) {
	m := mount(t, false)
	const off = 0x2000
	m.create(t, "2000", 0)
	if err := os.Truncate(m.path("2000"), 777); err != nil {
		t.Fatal(err)
	}
	// Drop the kernel dentry and inode, so the next lookup asks the daemon.
	if errno := m.filesystem.root.NotifyEntry("2000"); errno != 0 {
		t.Fatalf("NotifyEntry() = %v", errno)
	}
	if os.Geteuid() == 0 {
		_ = os.WriteFile("/proc/sys/vm/drop_caches", []byte("2"), 0)
	}
	for _, name := range []string{"2000", "02000", "000000000002000"} {
		if size := stat(t, m.path(name)).Size; size != 777 {
			t.Errorf("size of %s = %d, want 777", name, size)
		}
	}
	if got := m.filesystem.createdFile(off).size.Load(); got != 777 {
		t.Errorf("daemon size = %d, want 777", got)
	}
}

func TestMountedFallocate(t *testing.T) {
	m := mount(t, false)
	const off = 0x3000
	limit := int64(testDevSize - off)
	f, err := os.OpenFile(m.path("3000"), os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	if err := f.Truncate(100); err != nil {
		t.Fatal(err)
	}
	fd := int(f.Fd())
	tests := []struct {
		name     string
		mode     uint32
		at, len  int64
		want     error
		wantSize int64
	}{
		{name: "keep size", mode: unix.FALLOC_FL_KEEP_SIZE, at: 0, len: 5000, wantSize: 100},
		{name: "mode 0 grows", mode: 0, at: 0, len: 5000, wantSize: 5000},
		{name: "mode 0 inside size", mode: 0, at: 0, len: 10, wantSize: 5000},
		{name: "mode 0 past device end", mode: 0, at: 0, len: limit + 1, want: syscall.ENOSPC, wantSize: 5000},
		{name: "keep size past device end", mode: unix.FALLOC_FL_KEEP_SIZE, at: limit, len: 1, want: syscall.ENOSPC, wantSize: 5000},
		{
			name: "punch hole", mode: unix.FALLOC_FL_PUNCH_HOLE | unix.FALLOC_FL_KEEP_SIZE, at: 0, len: 10,
			want: syscall.EOPNOTSUPP, wantSize: 5000,
		},
		{name: "zero range", mode: unix.FALLOC_FL_ZERO_RANGE, at: 0, len: 10, want: syscall.EOPNOTSUPP, wantSize: 5000},
		{name: "mode 0 to device end", mode: 0, at: 0, len: limit, wantSize: limit},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := unix.Fallocate(fd, tt.mode, tt.at, tt.len)
			if !errors.Is(err, tt.want) {
				t.Fatalf("fallocate = %v, want %v", err, tt.want)
			}
			if size := stat(t, m.path("3000")).Size; size != tt.wantSize {
				t.Errorf("size = %d, want %d", size, tt.wantSize)
			}
			m.checkBacking(t, m.data)
		})
	}
}

// TestMountedMmap writes through a shared mapping of a file whose size is
// not a multiple of the page size. The bytes after the file end belong to
// the next extent and must not change.
func TestMountedMmap(t *testing.T) {
	mapper := startMapper(t)
	m := mount(t, false)
	const off = 0x5000
	const size = 5000
	f, err := os.OpenFile(m.path("5000"), os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	if err := f.Truncate(size); err != nil {
		t.Fatal(err)
	}
	payload := bytes.Repeat([]byte{0xa5, 0x5a}, size/2)
	reply := mapper.mapAndWrite(t, mapRequest{Path: m.path("5000"), Size: size, Payload: payload, Msync: true})
	if !bytes.Equal(reply.Before, m.data[off:off+size]) {
		t.Error("mapping does not show the device data")
	}
	if reply.Msync != "" || reply.Close != "" {
		t.Fatalf("msync: %q, close: %q, want success", reply.Msync, reply.Close)
	}
	if err := f.Sync(); err != nil {
		t.Fatalf("fsync: %v", err)
	}
	want := bytes.Clone(m.data)
	copy(want[off:], payload)
	m.checkBacking(t, want)
}

// TestMountedMmapClose writes through a shared mapping and closes the file
// without msync. The kernel writes the dirty pages back before FLUSH.
func TestMountedMmapClose(t *testing.T) {
	mapper := startMapper(t)
	m := mount(t, false)
	const off = 0x7000
	const size = 6000
	m.create(t, "7000", size)
	payload := bytes.Repeat([]byte{0x3c}, size)
	// The mapper writes through the mapping, unmaps and closes without msync.
	if reply := mapper.mapAndWrite(t, mapRequest{Path: m.path("7000"), Size: size, Payload: payload}); reply.Close != "" {
		t.Fatalf("close: %s", reply.Close)
	}
	want := bytes.Clone(m.data)
	copy(want[off:], payload)
	m.checkBacking(t, want)
}

func TestMountedDeviceEnd(t *testing.T) {
	m := mount(t, false)
	const off = testDevSize - 100
	f, err := os.OpenFile(m.path(fmt.Sprintf("%x", off)), os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	want := bytes.Clone(m.data)
	tests := []struct {
		name   string
		at     int64
		length int
		want   error
	}{
		{name: "ends at device end", at: 0, length: 100},
		{name: "last byte", at: 99, length: 1},
		{name: "crosses device end", at: 0, length: 101, want: syscall.ENOSPC},
		{name: "crosses by one page", at: 50, length: 4096, want: syscall.ENOSPC},
		{name: "starts at device end", at: 100, length: 1, want: syscall.ENOSPC},
		{name: "starts past device end", at: 1 << 30, length: 1, want: syscall.ENOSPC},
	}
	for i, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			payload := bytes.Repeat([]byte{byte(i + 1)}, tt.length)
			_, err := f.WriteAt(payload, tt.at)
			if !errors.Is(err, tt.want) {
				t.Fatalf("pwrite = %v, want %v", err, tt.want)
			}
			if tt.want == nil {
				copy(want[off+tt.at:], payload)
			}
			m.checkBacking(t, want)
		})
	}
	if size := stat(t, f.Name()).Size; size != 100 {
		t.Errorf("size = %d, want 100", size)
	}
}

// TestMountedReadOnly checks that the daemon, not the kernel, enforces a
// read-only mount: a seeder may open O_RDWR and set the file size, and every
// other change gives EROFS without a byte reaching the device.
func TestMountedReadOnly(t *testing.T) {
	mapper := startMapper(t)
	m := mount(t, true)
	path := m.path("1000")
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, m.data[0x1000:]) {
		t.Error("read-only read returned wrong data")
	}

	for _, flags := range []int{os.O_WRONLY, os.O_RDWR} {
		f, err := os.OpenFile(path, flags, 0)
		if err != nil {
			t.Errorf("open %#o: %v", flags, err)
			continue
		}
		_ = f.Close()
	}

	// Transmission sets the torrent size of a larger file, also to seed.
	f, err := os.OpenFile(m.path("2000"), os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(100); err != nil {
		t.Errorf("ftruncate to 100: %v", err)
	}
	_ = f.Close()
	if size := stat(t, m.path("2000")).Size; size != 100 {
		t.Errorf("size after ftruncate = %d, want 100", size)
	}
	if got, err := os.ReadFile(m.path("02000")); err != nil || !bytes.Equal(got, m.data[0x2000:0x2000+100]) {
		t.Errorf("read after ftruncate: %d bytes, %v", len(got), err)
	}

	writable, err := os.OpenFile(m.path("4000"), os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = writable.Close() }()
	fd := int(writable.Fd())

	tests := []struct {
		name string
		op   func() error
	}{
		{name: "open truncate", op: func() error {
			f, err := os.OpenFile(m.path("3000"), os.O_RDWR|os.O_TRUNC, 0)
			if err == nil {
				_ = f.Close()
			}
			return err
		}},
		{name: "create malformed", op: func() error {
			f, err := os.OpenFile(m.path("zz"), os.O_CREATE|os.O_WRONLY, 0o644)
			if err == nil {
				_ = f.Close()
			}
			return err
		}},
		{name: "truncate to zero", op: func() error { return os.Truncate(path, 0) }},
		{name: "write", op: func() error {
			_, err := writable.WriteAt(bytes.Repeat([]byte{0xee}, 4096), 0)
			return err
		}},
		{name: "fallocate", op: func() error { return unix.Fallocate(fd, 0, 0, 4096) }},
		{name: "fallocate keep size", op: func() error { return unix.Fallocate(fd, unix.FALLOC_FL_KEEP_SIZE, 0, 4096) }},
		{name: "unlink", op: func() error { return syscall.Unlink(path) }},
		{name: "rename", op: func() error { return syscall.Rename(path, m.path("2000")) }},
		{name: "mkdir", op: func() error { return syscall.Mkdir(m.path("zz"), 0o755) }},
		{name: "symlink", op: func() error { return syscall.Symlink("1000", m.path("zz")) }},
		{name: "link", op: func() error { return syscall.Link(path, m.path("zz")) }},
		{name: "mknod", op: func() error { return syscall.Mknod(m.path("zz"), syscall.S_IFIFO|0o644, 0) }},
		{name: "chmod", op: func() error { return syscall.Chmod(path, 0o600) }},
		{name: "chown", op: func() error { return syscall.Chown(path, os.Getuid(), os.Getgid()) }},
		{name: "utimens", op: func() error { return unix.UtimesNano(path, make([]unix.Timespec, 2)) }},
		{name: "access write", op: func() error { return unix.Access(path, unix.W_OK) }},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if err := tt.op(); !errors.Is(err, syscall.EROFS) {
				t.Errorf("error = %v, want EROFS", err)
			}
		})
	}
	// A failed write must not leave its bytes in the page cache.
	if got, err := os.ReadFile(m.path("4000")); err != nil || !bytes.Equal(got[:4096], m.data[0x4000:0x4000+4096]) {
		t.Errorf("read after a failed write shows other data: %v", err)
	}

	request := mapRequest{Path: m.path("5000"), Size: 8192, Payload: bytes.Repeat([]byte{0x77}, 8192), Msync: true}
	if reply := mapper.mapAndWrite(t, request); reply.Msync == "" {
		t.Error("msync of a shared write on a read-only mount succeeded")
	}

	m.checkBacking(t, m.data)
}

func TestMountedDenied(t *testing.T) {
	m := mount(t, false)
	path := m.path("1000")
	m.create(t, "1000", sizeLimit(0x1000))
	tests := []struct {
		name string
		op   func() error
		want []syscall.Errno
	}{
		{name: "rename", op: func() error { return syscall.Rename(path, m.path("2000")) }, want: []syscall.Errno{syscall.EPERM}},
		{name: "rename to malformed", op: func() error { return syscall.Rename(path, m.path("zz")) }, want: []syscall.Errno{syscall.EPERM}},
		{name: "mkdir", op: func() error { return syscall.Mkdir(m.path("zz"), 0o755) }, want: []syscall.Errno{syscall.EPERM}},
		// The kernel answers rmdir of a regular file itself.
		{name: "rmdir", op: func() error { return syscall.Rmdir(path) }, want: []syscall.Errno{syscall.EPERM, syscall.ENOTDIR}},
		{name: "symlink", op: func() error { return syscall.Symlink("1000", m.path("zz")) }, want: []syscall.Errno{syscall.EPERM}},
		{name: "link", op: func() error { return syscall.Link(path, m.path("zz")) }, want: []syscall.Errno{syscall.EPERM}},
		{name: "mknod", op: func() error { return syscall.Mknod(m.path("zz"), syscall.S_IFIFO|0o644, 0) }, want: []syscall.Errno{syscall.EPERM}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := tt.op()
			for _, want := range tt.want {
				if errors.Is(err, want) {
					return
				}
			}
			t.Errorf("error = %v, want one of %v", err, tt.want)
		})
	}
	if size := stat(t, path).Size; size != testDevSize-0x1000 {
		t.Errorf("size changed to %d", size)
	}
	m.checkBacking(t, m.data)
}

// TestMountedAttributeNoOps checks that chmod, chown and utimens succeed and
// change nothing, on a file and on the root.
func TestMountedAttributeNoOps(t *testing.T) {
	m := mount(t, false)
	m.create(t, "1000", 100)
	for _, path := range []string{m.path("1000"), m.dir} {
		before := stat(t, path)
		ops := map[string]func() error{
			"chmod":   func() error { return syscall.Chmod(path, 0o600) },
			"chown":   func() error { return syscall.Chown(path, os.Getuid(), os.Getgid()) },
			"utimens": func() error { return unix.UtimesNano(path, make([]unix.Timespec, 2)) },
			"touch":   func() error { return unix.UtimesNano(path, nil) },
		}
		for name, op := range ops {
			if err := op(); err != nil {
				t.Errorf("%s %s: %v", name, path, err)
			}
		}
		after := stat(t, path)
		if after.Mode != before.Mode || after.Uid != before.Uid || after.Gid != before.Gid ||
			after.Mtim != before.Mtim || after.Size != before.Size {
			t.Errorf("%s: attributes changed from %+v to %+v", path, before, after)
		}
	}
	m.checkBacking(t, m.data)
}

// TestMountedIoctlAndSeek checks the go-fuse defaults: no ioctl reaches the
// device, and the file is all data for SEEK_DATA and SEEK_HOLE.
func TestMountedIoctlAndSeek(t *testing.T) {
	m := mount(t, false)
	m.create(t, "6000", sizeLimit(0x6000))
	f, err := os.OpenFile(m.path("6000"), os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	fd := int(f.Fd())

	if _, err := unix.IoctlGetInt(fd, unix.FS_IOC_GETFLAGS); !errors.Is(err, syscall.ENOTTY) {
		t.Errorf("FS_IOC_GETFLAGS = %v, want ENOTTY", err)
	}
	discard := [2]uint64{0, 4096}
	_, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), unix.BLKDISCARD, uintptr(unsafe.Pointer(&discard[0])))
	if errno == 0 {
		t.Error("BLKDISCARD succeeded on a file")
	}
	m.checkBacking(t, m.data)

	size := int64(testDevSize - 0x6000)
	if got, err := unix.Seek(fd, 100, unix.SEEK_DATA); err != nil || got != 100 {
		t.Errorf("SEEK_DATA = %d, %v, want 100", got, err)
	}
	if got, err := unix.Seek(fd, 100, unix.SEEK_HOLE); err != nil || got != size {
		t.Errorf("SEEK_HOLE = %d, %v, want %d", got, err, size)
	}
}

func TestMountedStatfs(t *testing.T) {
	m := mount(t, false)
	var st unix.Statfs_t
	if err := unix.Statfs(m.dir, &st); err != nil {
		t.Fatal(err)
	}
	if total := st.Blocks * uint64(st.Frsize); total != testDevSize {
		t.Errorf("total = %d, want %d", total, testDevSize)
	}
	if st.Bfree != st.Blocks || st.Bavail != st.Blocks {
		t.Errorf("free = %d, available = %d, want %d", st.Bfree, st.Bavail, st.Blocks)
	}
	if st.Flags&unix.ST_RDONLY != 0 {
		t.Error("statfs reports a read-only mount")
	}
}

// TestMountedOffset serves the device from a base that is not aligned. Each
// name counts from the base, every limit uses the served size, and the bytes
// before the base never change.
func TestMountedOffset(t *testing.T) {
	const base = 12345
	const served = testDevSize - base

	t.Run("read-write", func(t *testing.T) {
		m := mountAt(t, false, base)
		want := bytes.Clone(m.data)

		f := m.open(t, "0", os.O_CREATE|os.O_RDWR, 0o644)
		payload := []byte("served area starts here")
		if _, err := f.WriteAt(payload, 0); err != nil {
			t.Fatalf("write at name 0: %v", err)
		}
		copy(want[base:], payload)
		got, err := os.ReadFile(m.path("00"))
		if err != nil || !bytes.Equal(got, payload) {
			t.Errorf("read through 00 = %q, %v, want %q", got, err, payload)
		}

		if err := f.Truncate(served); err != nil {
			t.Errorf("truncate to the served size: %v", err)
		}
		if err := f.Truncate(served + 1); !errors.Is(err, syscall.EFBIG) {
			t.Errorf("truncate past the served size = %v, want EFBIG", err)
		}

		endName := fmt.Sprintf("%x", served-100)
		end := m.open(t, endName, os.O_CREATE|os.O_RDWR, 0o644)
		tail := bytes.Repeat([]byte{0x5a}, 100)
		if _, err := end.WriteAt(tail, 0); err != nil {
			t.Errorf("write up to the device end: %v", err)
		}
		copy(want[testDevSize-100:], tail)
		if _, err := end.WriteAt(append(tail, 1), 0); !errors.Is(err, syscall.ENOSPC) {
			t.Errorf("write past the device end = %v, want ENOSPC", err)
		}

		outside, err := os.OpenFile(m.path(fmt.Sprintf("%x", served)), os.O_CREATE|os.O_RDWR, 0o644)
		if err == nil {
			_ = outside.Close()
		}
		if !errors.Is(err, syscall.ENXIO) {
			t.Errorf("create at the served size = %v, want ENXIO", err)
		}

		var st unix.Statfs_t
		if err := unix.Statfs(m.dir, &st); err != nil {
			t.Fatal(err)
		}
		if total := st.Blocks * uint64(st.Frsize); total != served {
			t.Errorf("statfs total = %d, want the served size %d", total, served)
		}
		m.checkBacking(t, want)
	})

	t.Run("read-only", func(t *testing.T) {
		m := mountAt(t, true, base)
		if size := stat(t, m.path("0")).Size; size != served {
			t.Errorf("default size of 0 = %d, want the served size %d", size, served)
		}
		got, err := os.ReadFile(m.path("10"))
		if err != nil || !bytes.Equal(got, m.data[base+0x10:]) {
			t.Errorf("read of 10 = %d bytes, %v, want the data from device byte %d", len(got), err, base+0x10)
		}
		var st syscall.Stat_t
		if err := syscall.Stat(m.path(fmt.Sprintf("%x", served)), &st); !errors.Is(err, syscall.ENXIO) {
			t.Errorf("stat at the served size = %v, want ENXIO", err)
		}
		m.checkBacking(t, m.data)
	})
}

func TestMountedFsync(t *testing.T) {
	m := mount(t, false)
	f, err := os.OpenFile(m.path("4000"), os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	payload := []byte("durable")
	if _, err := f.WriteAt(payload, 3); err != nil {
		t.Fatal(err)
	}
	if err := f.Sync(); err != nil {
		t.Errorf("fsync: %v", err)
	}
	if err := unix.Fdatasync(int(f.Fd())); err != nil {
		t.Errorf("fdatasync: %v", err)
	}
	want := bytes.Clone(m.data)
	copy(want[0x4000+3:], payload)
	m.checkBacking(t, want)
}

func TestMountedReaddirAndAccess(t *testing.T) {
	m := mount(t, false)
	for _, name := range []string{"3000", "0001", "2a"} {
		m.create(t, name, 10)
	}
	stat(t, m.path("1")) // another spelling adds no entry
	if err := syscall.Unlink(m.path("002A")); err != nil {
		t.Fatalf("unlink 002A: %v", err)
	}
	m.create(t, "100", 10)
	entries, err := os.ReadDir(m.dir)
	if err != nil {
		t.Fatal(err)
	}
	names := make([]string, 0, len(entries))
	for _, entry := range entries {
		names = append(names, entry.Name())
	}
	if got := strings.Join(names, " "); got != "0001 100 3000" {
		t.Errorf("readdir = %q, want the created names in offset order", got)
	}
	if err := unix.Access(m.path("3000"), unix.R_OK|unix.W_OK); err != nil {
		t.Errorf("access(R_OK|W_OK) = %v", err)
	}
	if err := unix.Access(m.dir, unix.R_OK|unix.W_OK|unix.X_OK); err != nil {
		t.Errorf("access on the root = %v", err)
	}
}

func TestMountedCreateExclusive(t *testing.T) {
	m := mount(t, false)
	exclusive := os.O_CREATE | os.O_EXCL | os.O_RDWR
	f, err := os.OpenFile(m.path("1000"), exclusive, 0o644)
	if err != nil {
		t.Fatalf("first O_EXCL create: %v", err)
	}
	_ = f.Close()
	for _, name := range []string{"1000", "01000"} {
		f, err := os.OpenFile(m.path(name), exclusive, 0o644)
		if err == nil {
			_ = f.Close()
		}
		if !errors.Is(err, syscall.EEXIST) {
			t.Errorf("O_EXCL create of %s = %v, want EEXIST", name, err)
		}
	}
}

// TestMountedUnlinkAndCreate unlinks a file under one spelling and creates
// it again under the same and under another spelling. The new file must
// start empty and must not show the page cache of the old one.
func TestMountedUnlinkAndCreate(t *testing.T) {
	m := mount(t, false)
	const off = 0x5000
	old := bytes.Repeat([]byte{0x11}, 6000)
	fresh := bytes.Repeat([]byte{0x22}, 6000)
	for _, spellings := range [][2]string{{"5000", "5000"}, {"0005000", "5000"}} {
		created, again := spellings[0], spellings[1]
		f := m.open(t, created, os.O_CREATE|os.O_RDWR, 0o644)
		if _, err := f.WriteAt(old, 0); err != nil {
			t.Fatal(err)
		}
		// Fill the page cache of the old inode.
		if _, err := f.ReadAt(make([]byte, len(old)), 0); err != nil {
			t.Fatal(err)
		}
		inode := stat(t, m.path("00005000")).Ino
		if err := syscall.Unlink(m.path("05000")); err != nil {
			t.Fatalf("unlink: %v", err)
		}
		for _, name := range []string{created, again, "00005000"} {
			var st syscall.Stat_t
			if err := syscall.Stat(m.path(name), &st); !errors.Is(err, syscall.ENOENT) {
				t.Errorf("stat %s after unlink = %v, want ENOENT", name, err)
			}
		}
		// The open handle keeps working.
		if _, err := f.ReadAt(make([]byte, 10), 0); err != nil {
			t.Errorf("read through the unlinked handle: %v", err)
		}
		_ = f.Close()

		// Change the disk behind the page cache of the old inode.
		backing, err := os.OpenFile(m.backing, os.O_WRONLY, 0)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := backing.WriteAt(fresh, off); err != nil {
			t.Fatal(err)
		}
		_ = backing.Close()

		m.create(t, again, 0)
		if size := stat(t, m.path(again)).Size; size != 0 {
			t.Errorf("size of the new file = %d, want 0", size)
		}
		if got := stat(t, m.path(again)).Ino; got != inode {
			t.Errorf("inode number = %d, want %d: it comes from the offset", got, inode)
		}
		if err := os.Truncate(m.path(again), int64(len(fresh))); err != nil {
			t.Fatal(err)
		}
		got, err := os.ReadFile(m.path(again))
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(got, fresh) {
			t.Error("the new file shows old page cache data")
		}
		if err := syscall.Unlink(m.path(again)); err != nil {
			t.Fatal(err)
		}
	}
}

// TestMountedUnwrittenRead reads a range below the size that no client
// wrote.
func TestMountedUnwrittenRead(t *testing.T) {
	m := mount(t, false)
	const off = 0x8000
	m.create(t, "8000", 5000)
	got, err := os.ReadFile(m.path("8000"))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, m.data[off:off+5000]) {
		t.Error("an unwritten range does not show the disk data")
	}
}

// TestMountedCreateUnlinkRace creates, writes, reads and unlinks files from
// many goroutines, with several spellings of each offset.
func TestMountedCreateUnlinkRace(t *testing.T) {
	m := mount(t, false)
	var wg sync.WaitGroup
	for worker := range 16 {
		wg.Go(func() {
			off := int64(worker) * 0x10000
			payload := bytes.Repeat([]byte{byte(worker + 1)}, 3000)
			for round := range 20 {
				name := fmt.Sprintf("%0*x", 1+round%8, off)
				f, err := os.OpenFile(m.path(name), os.O_CREATE|os.O_RDWR, 0o644)
				if err != nil {
					t.Errorf("create %s: %v", name, err)
					return
				}
				if _, err := f.WriteAt(payload, int64(round)); err != nil {
					t.Errorf("write %s: %v", name, err)
				}
				buf := make([]byte, len(payload))
				if _, err := f.ReadAt(buf, int64(round)); err != nil || !bytes.Equal(buf, payload) {
					t.Errorf("read back %s: %v", name, err)
				}
				_ = f.Close()
				// Another goroutine looks up the same offset meanwhile.
				_, _ = os.Stat(m.path(fmt.Sprintf("%x", off)))
				if err := syscall.Unlink(m.path(name)); err != nil {
					t.Errorf("unlink %s: %v", name, err)
				}
			}
		})
		wg.Go(func() {
			for range 50 {
				_, _ = os.ReadDir(m.dir)
				_, _ = os.Stat(m.path(fmt.Sprintf("%08x", int64(worker)*0x10000)))
			}
		})
	}
	wg.Wait()
	entries, err := os.ReadDir(m.dir)
	if err != nil || len(entries) != 0 {
		t.Errorf("readdir after the race = %d entries, %v, want 0", len(entries), err)
	}
}

func TestMountedConcurrentWrites(t *testing.T) {
	m := mount(t, false)
	writes, growOff, growEnd := concurrentPlan()
	for _, w := range writes {
		m.create(t, fmt.Sprintf("%x", w.off), sizeLimit(w.off))
	}
	if err := os.Truncate(m.path(fmt.Sprintf("%x", growOff)), 0); err != nil {
		t.Fatal(err)
	}

	var wg sync.WaitGroup
	for i, w := range writes {
		wg.Go(func() {
			// Alias names reach the same inode.
			name := fmt.Sprintf("%0*x", 1+i%20, w.off)
			f, err := os.OpenFile(m.path(name), os.O_WRONLY, 0)
			if err != nil {
				t.Errorf("open %s: %v", name, err)
				return
			}
			defer func() { _ = f.Close() }()
			if _, err := f.WriteAt(w.payload, w.at); err != nil {
				t.Errorf("pwrite %s at %d: %v", name, w.at, err)
			}
		})
	}
	wg.Wait()

	want := bytes.Clone(m.data)
	for _, w := range writes {
		copy(want[w.off+w.at:], w.payload)
	}
	m.checkBacking(t, want)
	if size := stat(t, m.path(fmt.Sprintf("%x", growOff))).Size; size != growEnd {
		t.Errorf("size after concurrent growth = %d, want %d", size, growEnd)
	}
}

// alignedBuffer returns a buffer of size bytes that starts at a page
// boundary, as O_DIRECT needs.
func alignedBuffer(size int) []byte {
	buf := make([]byte, size+pageSize)
	shift := (pageSize - int(uintptr(unsafe.Pointer(&buf[0]))%pageSize)) % pageSize
	return buf[shift : shift+size]
}

const pageSize = 4096

// TestMountedUnalignedRead reads files whose device offset is not page
// aligned, up to a tail that is not a page multiple. The kernel takes a short
// READ reply as the end of the file and shrinks the file size. A splice of
// such a range into a pipe without one spare page comes back short, so the
// daemon must fill every reply itself.
func TestMountedUnalignedRead(t *testing.T) {
	m := mount(t, false)
	// 4087 bytes into a page: the data of n full pages touches n+1 pages.
	const off = 0xff7
	name := fmt.Sprintf("%x", off)

	// One O_DIRECT read is one READ request of the same size. 254 pages and
	// 100 bytes touch 256 pages: with the reply header, one page more than
	// the largest pipe of go-fuse (pipe-max-size, 1 MiB by default).
	t.Run("direct", func(t *testing.T) {
		const size = 254*pageSize + 100
		m.create(t, name, size)
		defer func() { _ = syscall.Unlink(m.path(name)) }()
		f := m.open(t, name, os.O_RDONLY|syscall.O_DIRECT, 0)
		buf := alignedBuffer(size)
		// One pread, because os.File.ReadAt would hide a short read.
		n, err := unix.Pread(int(f.Fd()), buf, 0)
		if err != nil || n != size {
			t.Fatalf("O_DIRECT pread = %d, %v, want %d bytes", n, err, size)
		}
		if !bytes.Equal(buf, m.data[off:off+size]) {
			t.Error("O_DIRECT pread returned wrong data")
		}
	})

	// Buffered reads end in a tail of n pages and 100 bytes, where n+2 is a
	// pipe size of go-fuse in pages.
	for _, pages := range []int{14, 30, 62, 126, 254} {
		t.Run(fmt.Sprintf("buffered %d pages", pages), func(t *testing.T) {
			size := pages*pageSize + 100
			m.create(t, name, int64(size))
			defer func() { _ = syscall.Unlink(m.path(name)) }()
			got, err := os.ReadFile(m.path(name))
			if err != nil {
				t.Fatal(err)
			}
			if len(got) != size {
				t.Fatalf("read %d bytes, want %d: a short reply ended the file", len(got), size)
			}
			if !bytes.Equal(got, m.data[off:off+size]) {
				t.Error("read returned wrong data")
			}
			if st := stat(t, m.path(name)); st.Size != int64(size) {
				t.Errorf("size after the read = %d, want %d", st.Size, size)
			}
		})
	}
}
