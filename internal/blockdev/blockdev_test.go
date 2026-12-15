// SPDX-License-Identifier: GPL-2.0-or-later

package blockdev

import (
	"bytes"
	"errors"
	"math"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

func writeFile(t *testing.T, size int) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "disk.img")
	data := make([]byte, size)
	for i := range data {
		data[i] = byte(i * 7)
	}
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestOpen(t *testing.T) {
	dir := t.TempDir()
	regular := writeFile(t, 12345)
	empty := filepath.Join(dir, "empty")
	if err := os.WriteFile(empty, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink(regular, link); err != nil {
		t.Fatal(err)
	}
	fifo := filepath.Join(dir, "fifo")
	if err := unix.Mkfifo(fifo, 0o600); err != nil {
		t.Fatal(err)
	}

	tests := []struct {
		name     string
		path     string
		writable bool
		wantSize int64
		wantErr  error
	}{
		{name: "regular read-only", path: regular, wantSize: 12345},
		{name: "regular read-write", path: regular, writable: true, wantSize: 12345},
		{name: "symlink to regular", path: link, wantSize: 12345},
		{name: "empty file", path: empty, wantErr: ErrEmpty},
		{name: "directory", path: dir, wantErr: ErrUnsupportedType},
		{name: "fifo", path: fifo, wantErr: ErrUnsupportedType},
		{name: "character device", path: "/dev/null", wantErr: ErrUnsupportedType},
		{name: "missing", path: filepath.Join(dir, "missing"), wantErr: os.ErrNotExist},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			d, err := Open(tt.path, tt.writable)
			if tt.wantErr != nil {
				if !errors.Is(err, tt.wantErr) {
					t.Fatalf("Open() error = %v, want %v", err, tt.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("Open() error = %v", err)
			}
			defer func() { _ = d.Close() }()
			if d.Size() != tt.wantSize {
				t.Errorf("Size() = %d, want %d", d.Size(), tt.wantSize)
			}
			if d.Writable() != tt.writable {
				t.Errorf("Writable() = %v, want %v", d.Writable(), tt.writable)
			}
			if d.IsBlock() {
				t.Error("IsBlock() = true for a regular file")
			}
		})
	}
}

func TestWriteAt(t *testing.T) {
	const size = 8192
	tests := []struct {
		name    string
		off     int64
		data    []byte
		wantErr error
	}{
		{name: "start", off: 0, data: []byte("abc")},
		{name: "middle", off: 4000, data: bytes.Repeat([]byte{0xee}, 300)},
		{name: "last byte", off: size - 1, data: []byte{1}},
		{name: "empty", off: 10, data: nil},
		{name: "negative offset", off: -1, data: []byte{1}, wantErr: unix.EINVAL},
		{name: "end overflows int64", off: math.MaxInt64, data: []byte{1, 2}, wantErr: unix.EFBIG},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			path := writeFile(t, size)
			before, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			d, err := Open(path, true)
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = d.Close() }()

			n, err := d.WriteAt(tt.data, tt.off)
			if tt.wantErr != nil {
				if !errors.Is(err, tt.wantErr) {
					t.Fatalf("WriteAt() error = %v, want %v", err, tt.wantErr)
				}
				return
			}
			if err != nil || n != len(tt.data) {
				t.Fatalf("WriteAt() = %d, %v, want %d, nil", n, err, len(tt.data))
			}
			if err := d.Sync(); err != nil {
				t.Fatalf("Sync() error = %v", err)
			}

			want := bytes.Clone(before)
			copy(want[tt.off:], tt.data)
			got, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(got, want) {
				t.Error("file content differs from the expected content")
			}

			buf := make([]byte, len(tt.data))
			if _, err := d.ReadAt(buf, tt.off); err != nil {
				t.Fatalf("ReadAt() error = %v", err)
			}
			if !bytes.Equal(buf, tt.data) {
				t.Error("ReadAt() did not return the written bytes")
			}
		})
	}
}

func TestWriteAtReadOnly(t *testing.T) {
	d, err := Open(writeFile(t, 4096), false)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = d.Close() }()
	if _, err := d.WriteAt([]byte{1}, 0); !errors.Is(err, unix.EBADF) {
		t.Fatalf("WriteAt() on a read-only device: error = %v, want EBADF", err)
	}
	if err := d.Sync(); err != nil {
		t.Fatalf("Sync() on a read-only device: error = %v", err)
	}
}

func TestSyncKeepsFirstError(t *testing.T) {
	d, err := Open(writeFile(t, 4096), true)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = d.Close() }()

	results := []error{unix.EINTR, nil, unix.EIO, nil, unix.ENOSPC, nil}
	calls := 0
	d.fsync = func(int) error {
		err := results[calls]
		calls++
		return err
	}
	// EINTR -> retry -> success; then EIO is kept for every later call.
	want := []error{nil, unix.EIO, unix.EIO, unix.EIO, unix.EIO}
	for i, w := range want {
		if err := d.Sync(); !errors.Is(err, w) {
			t.Fatalf("Sync() call %d = %v, want %v", i, err, w)
		}
	}
	if calls != len(results) {
		t.Errorf("fsync called %d times, want %d: each Sync must still sync", calls, len(results))
	}
}
