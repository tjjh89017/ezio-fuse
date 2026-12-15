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
	requireFuse(t)
	filesystem, backing, data := newTestFS(t, readOnly)
	dir := t.TempDir()
	server, err := filesystem.Mount(dir)
	if err != nil {
		t.Fatalf("Mount() error = %v", err)
	}
	t.Cleanup(func() {
		if err := server.Unmount(); err != nil {
			t.Errorf("Unmount() error = %v", err)
		}
	})
	return &mounted{dir: dir, backing: backing, data: data, filesystem: filesystem}
}

func (m *mounted) path(name string) string {
	return filepath.Join(m.dir, name)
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
	if size := stat(t, m.path("10")).Size; size != testDevSize-0x10 {
		t.Errorf("size after O_CREAT = %d, want %d", size, testDevSize-0x10)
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
	f, err := os.OpenFile(m.path("1000"), os.O_WRONLY|os.O_TRUNC, 0)
	if err != nil {
		t.Fatal(err)
	}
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
	limit := int64(testDevSize - off)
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
	if got := m.filesystem.sizeOf(off).Load(); got != 777 {
		t.Errorf("daemon size = %d, want 777", got)
	}
}

func TestMountedFallocate(t *testing.T) {
	m := mount(t, false)
	const off = 0x3000
	limit := int64(testDevSize - off)
	f, err := os.OpenFile(m.path("3000"), os.O_RDWR, 0)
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
	m := mount(t, false)
	const off = 0x5000
	const size = 5000
	f, err := os.OpenFile(m.path("5000"), os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	if err := f.Truncate(size); err != nil {
		t.Fatal(err)
	}
	mem, err := unix.Mmap(int(f.Fd()), 0, size, unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
	if err != nil {
		t.Fatalf("mmap: %v", err)
	}
	if !bytes.Equal(mem, m.data[off:off+size]) {
		t.Error("mapping does not show the device data")
	}
	payload := bytes.Repeat([]byte{0xa5, 0x5a}, size/2)
	copy(mem, payload)
	if err := unix.Msync(mem, unix.MS_SYNC); err != nil {
		t.Fatalf("msync: %v", err)
	}
	if err := unix.Munmap(mem); err != nil {
		t.Fatalf("munmap: %v", err)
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
	m := mount(t, false)
	const off = 0x7000
	const size = 6000
	f, err := os.OpenFile(m.path("7000"), os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(size); err != nil {
		t.Fatal(err)
	}
	mem, err := unix.Mmap(int(f.Fd()), 0, size, unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
	if err != nil {
		t.Fatalf("mmap: %v", err)
	}
	payload := bytes.Repeat([]byte{0x3c}, size)
	copy(mem, payload)
	if err := unix.Munmap(mem); err != nil {
		t.Fatalf("munmap: %v", err)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	want := bytes.Clone(m.data)
	copy(want[off:], payload)
	m.checkBacking(t, want)
}

func TestMountedDeviceEnd(t *testing.T) {
	m := mount(t, false)
	const off = testDevSize - 100
	f, err := os.OpenFile(m.path(fmt.Sprintf("%x", off)), os.O_RDWR, 0)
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

func TestMountedReadOnly(t *testing.T) {
	m := mount(t, true)
	path := m.path("1000")
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, m.data[0x1000:]) {
		t.Error("read-only read returned wrong data")
	}

	tests := []struct {
		name string
		op   func() error
	}{
		{name: "open write", op: func() error {
			f, err := os.OpenFile(path, os.O_WRONLY, 0)
			if err == nil {
				_ = f.Close()
			}
			return err
		}},
		{name: "open truncate", op: func() error {
			f, err := os.OpenFile(path, os.O_RDONLY|os.O_TRUNC, 0)
			if err == nil {
				_ = f.Close()
			}
			return err
		}},
		{name: "create", op: func() error {
			f, err := os.OpenFile(m.path("zz"), os.O_CREATE|os.O_WRONLY, 0o644)
			if err == nil {
				_ = f.Close()
			}
			return err
		}},
		{name: "truncate", op: func() error { return os.Truncate(path, 1) }},
		{name: "unlink", op: func() error { return syscall.Unlink(path) }},
		{name: "rename", op: func() error { return syscall.Rename(path, m.path("2000")) }},
		{name: "mkdir", op: func() error { return syscall.Mkdir(m.path("zz"), 0o755) }},
		{name: "symlink", op: func() error { return syscall.Symlink("1000", m.path("zz")) }},
		{name: "chmod", op: func() error { return syscall.Chmod(path, 0o600) }},
		{name: "utimens", op: func() error { return unix.UtimesNano(path, make([]unix.Timespec, 2)) }},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if err := tt.op(); !errors.Is(err, syscall.EROFS) {
				t.Errorf("error = %v, want EROFS", err)
			}
		})
	}

	var st unix.Statfs_t
	if err := unix.Statfs(m.dir, &st); err != nil {
		t.Fatal(err)
	}
	if st.Flags&unix.ST_RDONLY == 0 {
		t.Error("statfs does not report a read-only mount")
	}
	if err := unix.Access(path, unix.W_OK); !errors.Is(err, syscall.EROFS) {
		t.Errorf("access(W_OK) = %v, want EROFS", err)
	}
	m.checkBacking(t, m.data)
}

func TestMountedDenied(t *testing.T) {
	m := mount(t, false)
	path := m.path("1000")
	tests := []struct {
		name string
		op   func() error
		want []syscall.Errno
	}{
		{name: "unlink", op: func() error { return syscall.Unlink(path) }, want: []syscall.Errno{syscall.EPERM}},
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

func TestMountedFsync(t *testing.T) {
	m := mount(t, false)
	f, err := os.OpenFile(m.path("4000"), os.O_RDWR, 0)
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
	stat(t, m.path("0"))
	stat(t, m.path("1000"))
	entries, err := os.ReadDir(m.dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Errorf("readdir returned %d entries, want 0", len(entries))
	}
	if err := unix.Access(m.path("1000"), unix.R_OK|unix.W_OK); err != nil {
		t.Errorf("access(R_OK|W_OK) = %v", err)
	}
	if err := unix.Access(m.dir, unix.R_OK|unix.W_OK|unix.X_OK); err != nil {
		t.Errorf("access on the root = %v", err)
	}
}

func TestMountedConcurrentWrites(t *testing.T) {
	m := mount(t, false)
	writes, growOff, growEnd := concurrentPlan()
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
