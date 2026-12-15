// SPDX-License-Identifier: GPL-2.0-or-later

package filesystem

import (
	"bytes"
	"math"
	"math/rand/v2"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"testing"

	"github.com/hanwen/go-fuse/v2/fuse"
	"golang.org/x/sys/unix"

	"github.com/tjjh89017/ezio-fuse/internal/blockdev"
)

// testDevSize is not a multiple of 4096, so the last page is partial.
const testDevSize = 1<<20 + 1234

// newBacking writes a file of size random bytes and returns its path and
// content.
func newBacking(t *testing.T, size int) (string, []byte) {
	t.Helper()
	data := make([]byte, size)
	random := rand.New(rand.NewPCG(1, uint64(size)))
	for i := range data {
		data[i] = byte(random.Uint32())
	}
	path := filepath.Join(t.TempDir(), "disk.img")
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	return path, data
}

func newTestFS(t *testing.T, readOnly bool) (*FS, string, []byte) {
	t.Helper()
	path, data := newBacking(t, testDevSize)
	device, err := blockdev.Open(path, !readOnly)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = device.Close() })
	return New(device, Config{ReadOnly: readOnly}), path, data
}

func readBacking(t *testing.T, path string) []byte {
	t.Helper()
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return got
}

func TestResolve(t *testing.T) {
	filesystem, _, _ := newTestFS(t, false)
	tests := []struct {
		name      string
		want      int64
		wantErrno syscall.Errno
	}{
		{name: "0", want: 0},
		{name: "1000", want: 0x1000},
		{name: "1004d1", want: testDevSize - 1},
		{name: "001004D1", want: testDevSize - 1},
		{name: "1004d2", wantErrno: syscall.ENXIO},
		{name: "7fffffffffffffff", wantErrno: syscall.ENXIO},
		{name: "8000000000000000", wantErrno: syscall.ENXIO},
		{name: "zz", wantErrno: syscall.ENOENT},
		{name: "0x0", wantErrno: syscall.ENOENT},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, errno := filesystem.resolve(tt.name)
			if errno != tt.wantErrno {
				t.Fatalf("resolve(%q) errno = %v, want %v", tt.name, errno, tt.wantErrno)
			}
			if errno == 0 && got != tt.want {
				t.Errorf("resolve(%q) = %#x, want %#x", tt.name, got, tt.want)
			}
		})
	}
}

func TestSetattr(t *testing.T) {
	const off = 0x1000
	limit := uint64(testDevSize - off)
	tests := []struct {
		name      string
		readOnly  bool
		in        fuse.SetAttrIn
		wantErrno syscall.Errno
		wantSize  uint64
	}{
		{name: "shrink", in: fuse.SetAttrIn{Valid: fuse.FATTR_SIZE, Size: 10}, wantSize: 10},
		{name: "zero", in: fuse.SetAttrIn{Valid: fuse.FATTR_SIZE, Size: 0}, wantSize: 0},
		{name: "device end", in: fuse.SetAttrIn{Valid: fuse.FATTR_SIZE, Size: limit}, wantSize: limit},
		{
			name:     "size with times",
			in:       fuse.SetAttrIn{Valid: fuse.FATTR_SIZE | fuse.FATTR_MTIME | fuse.FATTR_MTIME_NOW | fuse.FATTR_CTIME, Size: 5},
			wantSize: 5,
		},
		{name: "past device end", in: fuse.SetAttrIn{Valid: fuse.FATTR_SIZE, Size: limit + 1}, wantErrno: syscall.EFBIG},
		{name: "int64 overflow", in: fuse.SetAttrIn{Valid: fuse.FATTR_SIZE, Size: math.MaxUint64}, wantErrno: syscall.EFBIG},
		{name: "chmod is a no-op", in: fuse.SetAttrIn{Valid: fuse.FATTR_MODE, Mode: 0o600}, wantSize: limit},
		{name: "chown is a no-op", in: fuse.SetAttrIn{Valid: fuse.FATTR_UID | fuse.FATTR_GID, Owner: fuse.Owner{Uid: 1}}, wantSize: limit},
		{name: "utimens is a no-op", in: fuse.SetAttrIn{Valid: fuse.FATTR_ATIME | fuse.FATTR_MTIME, Mtime: 1}, wantSize: limit},
		{name: "touch is a no-op", in: fuse.SetAttrIn{Valid: fuse.FATTR_MTIME | fuse.FATTR_MTIME_NOW}, wantSize: limit},
		{name: "size with chmod", in: fuse.SetAttrIn{Valid: fuse.FATTR_SIZE | fuse.FATTR_MODE, Size: 1, Mode: 0o600}, wantSize: 1},
		{name: "read-only size", readOnly: true, in: fuse.SetAttrIn{Valid: fuse.FATTR_SIZE, Size: 1}, wantErrno: syscall.EROFS},
		{name: "read-only chmod", readOnly: true, in: fuse.SetAttrIn{Valid: fuse.FATTR_MODE, Mode: 0o600}, wantErrno: syscall.EROFS},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			filesystem, path, before := newTestFS(t, tt.readOnly)
			n := filesystem.node(off)
			var out fuse.AttrOut
			errno := n.Setattr(t.Context(), nil, &tt.in, &out)
			if errno != tt.wantErrno {
				t.Fatalf("Setattr() = %v, want %v", errno, tt.wantErrno)
			}
			if errno == 0 {
				if out.Size != tt.wantSize {
					t.Errorf("Setattr() size = %d, want %d", out.Size, tt.wantSize)
				}
				var unchanged fuse.Attr
				filesystem.fileAttributes(off, int64(tt.wantSize), &unchanged)
				if out.Attr != unchanged {
					t.Errorf("Setattr() attributes = %+v, want %+v", out.Attr, unchanged)
				}
			}
			if !bytes.Equal(readBacking(t, path), before) {
				t.Error("Setattr() changed the device data")
			}
		})
	}
}

func TestAllocate(t *testing.T) {
	const off = 0x2000
	limit := uint64(testDevSize - off)
	tests := []struct {
		name       string
		readOnly   bool
		truncateTo int64
		off, size  uint64
		mode       uint32
		wantErrno  syscall.Errno
		wantSize   int64
	}{
		{name: "mode 0 grows", truncateTo: 100, off: 0, size: 5000, wantSize: 5000},
		{name: "mode 0 does not shrink", truncateTo: 9000, off: 0, size: 5000, wantSize: 9000},
		{name: "mode 0 to device end", truncateTo: 0, off: 10, size: limit - 10, wantSize: int64(limit)},
		{name: "keep size", truncateTo: 100, size: 5000, mode: unix.FALLOC_FL_KEEP_SIZE, wantSize: 100},
		{name: "past device end", truncateTo: 100, size: limit + 1, wantErrno: syscall.ENOSPC, wantSize: 100},
		{name: "keep size past device end", truncateTo: 100, off: limit, size: 1, mode: unix.FALLOC_FL_KEEP_SIZE, wantErrno: syscall.ENOSPC, wantSize: 100},
		{name: "offset overflow", truncateTo: 100, off: math.MaxUint64, size: 1, wantErrno: syscall.ENOSPC, wantSize: 100},
		{name: "sum overflow", truncateTo: 100, off: math.MaxInt64, size: math.MaxInt64, wantErrno: syscall.ENOSPC, wantSize: 100},
		{
			name: "punch hole", truncateTo: 100, size: 10,
			mode: unix.FALLOC_FL_PUNCH_HOLE | unix.FALLOC_FL_KEEP_SIZE, wantErrno: syscall.EOPNOTSUPP, wantSize: 100,
		},
		{name: "zero range", truncateTo: 100, size: 10, mode: unix.FALLOC_FL_ZERO_RANGE, wantErrno: syscall.EOPNOTSUPP, wantSize: 100},
		{name: "collapse range", truncateTo: 100, size: 10, mode: unix.FALLOC_FL_COLLAPSE_RANGE, wantErrno: syscall.EOPNOTSUPP, wantSize: 100},
		{name: "insert range", truncateTo: 100, size: 10, mode: unix.FALLOC_FL_INSERT_RANGE, wantErrno: syscall.EOPNOTSUPP, wantSize: 100},
		{name: "read-only", readOnly: true, truncateTo: -1, size: 10, wantErrno: syscall.EROFS, wantSize: int64(limit)},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			filesystem, path, before := newTestFS(t, tt.readOnly)
			if tt.truncateTo >= 0 {
				filesystem.sizeOf(off).Store(tt.truncateTo)
			}
			n := filesystem.node(off)
			if errno := n.Allocate(t.Context(), nil, tt.off, tt.size, tt.mode); errno != tt.wantErrno {
				t.Fatalf("Allocate() = %v, want %v", errno, tt.wantErrno)
			}
			if got := filesystem.sizeOf(off).Load(); got != tt.wantSize {
				t.Errorf("size after Allocate() = %d, want %d", got, tt.wantSize)
			}
			if !bytes.Equal(readBacking(t, path), before) {
				t.Error("Allocate() changed the device data")
			}
		})
	}
}

func TestWrite(t *testing.T) {
	const off = 0x3000
	limit := int64(testDevSize - off)
	tests := []struct {
		name       string
		readOnly   bool
		truncateTo int64
		at         int64
		length     int
		wantErrno  syscall.Errno
		wantSize   int64
	}{
		{name: "start", truncateTo: -1, at: 0, length: 100, wantSize: limit},
		{name: "grows after truncate", truncateTo: 0, at: 0, length: 100, wantSize: 100},
		{name: "grows past a hole", truncateTo: 10, at: 4096, length: 100, wantSize: 4196},
		{name: "inside the size", truncateTo: 5000, at: 0, length: 100, wantSize: 5000},
		{name: "ends at device end", truncateTo: -1, at: limit - 4096, length: 4096, wantSize: limit},
		{name: "crosses device end", truncateTo: -1, at: limit - 100, length: 4096, wantErrno: syscall.ENOSPC, wantSize: limit},
		{name: "starts at device end", truncateTo: -1, at: limit, length: 1, wantErrno: syscall.ENOSPC, wantSize: limit},
		{name: "offset overflow", truncateTo: -1, at: math.MaxInt64, length: 1, wantErrno: syscall.ENOSPC, wantSize: limit},
		{name: "negative offset", truncateTo: -1, at: -1, length: 1, wantErrno: syscall.EINVAL, wantSize: limit},
		{name: "read-only", readOnly: true, truncateTo: -1, at: 0, length: 1, wantErrno: syscall.EROFS, wantSize: limit},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			filesystem, path, before := newTestFS(t, tt.readOnly)
			if tt.truncateTo >= 0 {
				filesystem.sizeOf(off).Store(tt.truncateTo)
			}
			n := filesystem.node(off)
			data := bytes.Repeat([]byte{0x5a}, tt.length)
			written, errno := n.Write(t.Context(), nil, data, tt.at)
			if errno != tt.wantErrno {
				t.Fatalf("Write() errno = %v, want %v", errno, tt.wantErrno)
			}
			want := bytes.Clone(before)
			if errno == 0 {
				if int(written) != tt.length {
					t.Fatalf("Write() = %d bytes, want %d", written, tt.length)
				}
				copy(want[off+tt.at:], data)
			}
			if !bytes.Equal(readBacking(t, path), want) {
				t.Error("device data differs: a neighbor byte changed or a rejected write was written")
			}
			if got := filesystem.sizeOf(off).Load(); got != tt.wantSize {
				t.Errorf("size after Write() = %d, want %d", got, tt.wantSize)
			}
		})
	}
}

func TestRead(t *testing.T) {
	const off = 0x4000
	limit := int64(testDevSize - off)
	tests := []struct {
		name       string
		truncateTo int64
		at         int64
		length     int
		wantLen    int
	}{
		{name: "start", truncateTo: -1, at: 0, length: 4096, wantLen: 4096},
		{name: "clamped to device end", truncateTo: -1, at: limit - 10, length: 4096, wantLen: 10},
		{name: "at device end", truncateTo: -1, at: limit, length: 4096, wantLen: 0},
		{name: "past device end", truncateTo: -1, at: limit + 4096, length: 4096, wantLen: 0},
		{name: "clamped to virtual size", truncateTo: 100, at: 50, length: 4096, wantLen: 50},
		{name: "at virtual size", truncateTo: 100, at: 100, length: 4096, wantLen: 0},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			filesystem, _, data := newTestFS(t, false)
			if tt.truncateTo >= 0 {
				filesystem.sizeOf(off).Store(tt.truncateTo)
			}
			n := filesystem.node(off)
			res, errno := n.Read(t.Context(), nil, make([]byte, tt.length), tt.at)
			if errno != 0 {
				t.Fatalf("Read() errno = %v", errno)
			}
			got, status := res.Bytes(make([]byte, tt.length))
			if !status.Ok() {
				t.Fatalf("ReadResult.Bytes() status = %v", status)
			}
			if len(got) != tt.wantLen {
				t.Fatalf("Read() = %d bytes, want %d", len(got), tt.wantLen)
			}
			if tt.wantLen > 0 && !bytes.Equal(got, data[off+tt.at:off+tt.at+int64(tt.wantLen)]) {
				t.Error("Read() returned wrong data")
			}
		})
	}
}

func TestAccess(t *testing.T) {
	tests := []struct {
		name        string
		readOnly    bool
		isDirectory bool
		mask        uint32
		wantErrno   syscall.Errno
	}{
		{name: "file read", mask: unix.R_OK},
		{name: "file write", mask: unix.W_OK},
		{name: "file read write", mask: unix.R_OK | unix.W_OK},
		{name: "file exists", mask: unix.F_OK},
		{name: "file exec", mask: unix.X_OK, wantErrno: syscall.EACCES},
		{name: "dir search", isDirectory: true, mask: unix.X_OK | unix.W_OK},
		{name: "read-only file write", readOnly: true, mask: unix.W_OK, wantErrno: syscall.EROFS},
		{name: "read-only file read", readOnly: true, mask: unix.R_OK},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			filesystem, _, _ := newTestFS(t, tt.readOnly)
			var errno syscall.Errno
			if tt.isDirectory {
				errno = (&rootNode{filesystem: filesystem}).Access(t.Context(), tt.mask)
			} else {
				errno = filesystem.node(0).Access(t.Context(), tt.mask)
			}
			if errno != tt.wantErrno {
				t.Errorf("Access(%#o) = %v, want %v", tt.mask, errno, tt.wantErrno)
			}
		})
	}
}

func TestCreateErrors(t *testing.T) {
	tests := []struct {
		name      string
		readOnly  bool
		file      string
		flags     uint32
		wantErrno syscall.Errno
	}{
		{name: "malformed", file: "zz", flags: syscall.O_CREAT, wantErrno: syscall.EINVAL},
		{name: "prefix", file: "0x10", flags: syscall.O_CREAT, wantErrno: syscall.EINVAL},
		{name: "past device end", file: "1004d2", flags: syscall.O_CREAT, wantErrno: syscall.ENXIO},
		{name: "int64 overflow", file: "ffffffffffffffff", flags: syscall.O_CREAT, wantErrno: syscall.ENXIO},
		{name: "exclusive", file: "0", flags: syscall.O_CREAT | syscall.O_EXCL, wantErrno: syscall.EEXIST},
		{name: "read-only", readOnly: true, file: "0", flags: syscall.O_CREAT, wantErrno: syscall.EROFS},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			filesystem, _, _ := newTestFS(t, tt.readOnly)
			r := &rootNode{filesystem: filesystem}
			var out fuse.EntryOut
			_, _, _, errno := r.Create(t.Context(), tt.file, tt.flags, 0o644, &out)
			if errno != tt.wantErrno {
				t.Errorf("Create(%q) = %v, want %v", tt.file, errno, tt.wantErrno)
			}
		})
	}
}

func TestDeniedRootOps(t *testing.T) {
	for _, readOnly := range []bool{false, true} {
		filesystem, _, _ := newTestFS(t, readOnly)
		r := &rootNode{filesystem: filesystem}
		want := syscall.EPERM
		if readOnly {
			want = syscall.EROFS
		}
		ctx := t.Context()
		var entry fuse.EntryOut
		_, mkdir := r.Mkdir(ctx, "d", 0o755, &entry)
		_, mknod := r.Mknod(ctx, "n", syscall.S_IFIFO|0o644, 0, &entry)
		_, symlink := r.Symlink(ctx, "0", "s", &entry)
		_, link := r.Link(ctx, filesystem.node(0), "l", &entry)
		got := map[string]syscall.Errno{
			"mkdir":   mkdir,
			"mknod":   mknod,
			"symlink": symlink,
			"link":    link,
			"unlink":  r.Unlink(ctx, "0"),
			"rmdir":   r.Rmdir(ctx, "0"),
			"rename":  r.Rename(ctx, "0", r, "1", 0),
		}
		for op, errno := range got {
			if errno != want {
				t.Errorf("readOnly=%v %s = %v, want %v", readOnly, op, errno, want)
			}
		}

		wantSetattr := syscall.Errno(0)
		if readOnly {
			wantSetattr = syscall.EROFS
		}
		var out fuse.AttrOut
		if errno := r.Setattr(ctx, nil, &fuse.SetAttrIn{Valid: fuse.FATTR_MODE, Mode: 0o700}, &out); errno != wantSetattr {
			t.Errorf("readOnly=%v root setattr = %v, want %v", readOnly, errno, wantSetattr)
		}
		if !readOnly && out.Mode&0o777 != 0o777 {
			t.Errorf("root mode after chmod = %#o, want 0777", out.Mode)
		}
	}
}

func TestStatfs(t *testing.T) {
	tests := []struct {
		size      int
		wantBsize uint32
	}{
		{size: 1 << 20, wantBsize: 4096},
		{size: 1<<20 + 512, wantBsize: 512},
		{size: 1<<20 + 1, wantBsize: 1},
	}
	for _, tt := range tests {
		path, _ := newBacking(t, tt.size)
		device, err := blockdev.Open(path, false)
		if err != nil {
			t.Fatal(err)
		}
		var out fuse.StatfsOut
		New(device, Config{ReadOnly: true}).statfs(&out)
		_ = device.Close()
		if out.Bsize != tt.wantBsize || out.Frsize != tt.wantBsize {
			t.Errorf("size %d: bsize = %d, frsize = %d, want %d", tt.size, out.Bsize, out.Frsize, tt.wantBsize)
		}
		total := out.Blocks * uint64(out.Frsize)
		if total != uint64(tt.size) || out.Bfree != out.Blocks || out.Bavail != out.Blocks {
			t.Errorf("size %d: blocks %d, free %d, avail %d of %d bytes", tt.size, out.Blocks, out.Bfree, out.Bavail, out.Frsize)
		}
	}
}

// concurrentWrite is one write of a concurrency test. The ranges of all
// writes are disjoint on the device.
type concurrentWrite struct {
	off     int64
	at      int64
	payload []byte
}

// concurrentPlan returns disjoint writes into three files: one keeps its
// default size, and growOff is truncated to 0 first, so its writes grow it.
// It returns the writes and the largest end in growOff.
func concurrentPlan() ([]concurrentWrite, int64, int64) {
	const chunk = 3000
	const growOff = 0x80000
	writes := make([]concurrentWrite, 0, 48)
	var growEnd int64
	for i := range 48 {
		off := []int64{0, 0x40000, growOff}[i%3]
		at := int64(i/3)*chunk*2 + int64(i%5)
		payload := bytes.Repeat([]byte{byte(i + 1)}, chunk)
		writes = append(writes, concurrentWrite{off: off, at: at, payload: payload})
		if off == growOff {
			growEnd = max(growEnd, at+chunk)
		}
	}
	return writes, growOff, growEnd
}

func TestConcurrentWrites(t *testing.T) {
	filesystem, path, before := newTestFS(t, false)
	writes, growOff, growEnd := concurrentPlan()
	filesystem.sizeOf(growOff).Store(0)

	var wg sync.WaitGroup
	for _, w := range writes {
		wg.Go(func() {
			// A new node per write: nodes of one offset share the size.
			n := filesystem.node(w.off)
			if written, errno := n.Write(t.Context(), nil, w.payload, w.at); errno != 0 || int(written) != len(w.payload) {
				t.Errorf("Write(%#x+%d) = %d, %v", w.off, w.at, written, errno)
			}
		})
	}
	wg.Wait()

	want := bytes.Clone(before)
	for _, w := range writes {
		copy(want[w.off+w.at:], w.payload)
	}
	if !bytes.Equal(readBacking(t, path), want) {
		t.Error("device data differs after concurrent writes")
	}
	if got := filesystem.sizeOf(growOff).Load(); got != growEnd {
		t.Errorf("size after concurrent growth = %d, want %d", got, growEnd)
	}
	if got := filesystem.sizeOf(0).Load(); got != testDevSize {
		t.Errorf("size of the untouched file = %d, want %d", got, testDevSize)
	}
}
