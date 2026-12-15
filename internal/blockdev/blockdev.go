// SPDX-License-Identifier: GPL-2.0-or-later

// Package blockdev opens the backing device and does positioned I/O on it.
package blockdev

import (
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"sync"

	"github.com/hanwen/go-fuse/v2/fuse"
	"golang.org/x/sys/unix"
)

var (
	// ErrUnsupportedType is returned for a path that is neither a block
	// device nor a regular file.
	ErrUnsupportedType = errors.New("not a block device or regular file")
	// ErrEmpty is returned for a device or file of size zero.
	ErrEmpty = errors.New("device size is zero")
	// ErrBaseBeyondEnd is returned for a base at or past the device end.
	ErrBaseBeyondEnd = errors.New("offset is not before the device end")
)

// Device is the served area of an open block device or regular file: the
// bytes from base to the device end. Every offset given to a method counts
// from base, so a caller cannot forget to add it.
type Device struct {
	file *os.File
	fd   int
	path string
	// base is the device byte where the served area starts.
	base int64
	// size is the size of the served area: the device size minus base.
	size int64
	// sectorSize is the logical sector size of a block device, and 512 for
	// a regular file.
	sectorSize int64
	block      bool
	writable   bool
	// fsync is unix.Fsync, and a test replaces it.
	fsync func(fd int) error

	syncMu sync.Mutex
	// syncErr is the first failed sync. Linux reports a writeback error to
	// each open file description once, so a client fsync can take it and a
	// later sync would succeed although data is lost.
	syncErr error
}

// Open opens path for reading, or for reading and writing when writable is
// set. A block device opened for writing gets O_EXCL, so the kernel refuses
// it while a filesystem on it is mounted, and refuses a later mount of it.
// The served area starts at byte base, which must be before the device end.
func Open(path string, writable bool, base int64) (*Device, error) {
	if base < 0 {
		return nil, fmt.Errorf("%s: offset %d: %w", path, base, unix.EINVAL)
	}
	info, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	block, err := deviceKind(path, info.Mode())
	if err != nil {
		return nil, err
	}

	flags := os.O_RDONLY
	if writable {
		flags = os.O_RDWR
		if block {
			flags |= unix.O_EXCL
		}
	}
	file, err := os.OpenFile(path, flags, 0)
	if err != nil {
		return nil, err
	}

	d, err := newDevice(file, path, block, writable, base)
	if err != nil {
		_ = file.Close()
		return nil, err
	}
	return d, nil
}

func newDevice(file *os.File, path string, block, writable bool, base int64) (*Device, error) {
	// The path can change between stat and open, so check the opened file.
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	openedBlock, err := deviceKind(path, info.Mode())
	if err != nil {
		return nil, err
	}
	if openedBlock != block {
		return nil, fmt.Errorf("%s: file type changed while opening", path)
	}

	fd := int(file.Fd())
	size := info.Size()
	sectorSize := int64(512)
	if block {
		sector, err := unix.IoctlGetInt(fd, unix.BLKSSZGET)
		if err != nil {
			return nil, fmt.Errorf("%s: read sector size: %w", path, err)
		}
		sectorSize = int64(sector)
		n, err := unix.IoctlGetUint64(fd, unix.BLKGETSIZE64)
		if err != nil {
			return nil, fmt.Errorf("%s: read device size: %w", path, err)
		}
		if n > math.MaxInt64 {
			return nil, fmt.Errorf("%s: device size %d does not fit in int64", path, n)
		}
		size = int64(n)
	}
	if size <= 0 {
		return nil, fmt.Errorf("%s: %w", path, ErrEmpty)
	}
	if base >= size {
		return nil, fmt.Errorf("%s: offset %d (%#x), device size %d: %w", path, base, base, size, ErrBaseBeyondEnd)
	}

	return &Device{
		file:       file,
		fd:         fd,
		path:       path,
		base:       base,
		size:       size - base,
		sectorSize: sectorSize,
		block:      block,
		writable:   writable,
		fsync:      unix.Fsync,
	}, nil
}

// deviceKind reports whether mode is a block device, and rejects every type
// other than a block device or a regular file.
func deviceKind(path string, mode os.FileMode) (bool, error) {
	switch {
	case mode.IsRegular():
		return false, nil
	case mode&os.ModeDevice != 0 && mode&os.ModeCharDevice == 0:
		return true, nil
	default:
		return false, fmt.Errorf("%s: %w (mode %s)", path, ErrUnsupportedType, mode.Type())
	}
}

// Path returns the path given to Open.
func (d *Device) Path() string { return d.path }

// Size returns the size of the served area in bytes. It is fixed for the
// lifetime of d.
func (d *Device) Size() int64 { return d.size }

// SectorSize returns the logical sector size of a block device, and 512 for
// a regular file.
func (d *Device) SectorSize() int64 { return d.sectorSize }

// Base returns the device byte where the served area starts.
func (d *Device) Base() int64 { return d.base }

// IsBlock reports whether d is a block device.
func (d *Device) IsBlock() bool { return d.block }

// Writable reports whether d was opened for writing.
func (d *Device) Writable() bool { return d.writable }

// physical returns the device byte of offset off in the served area, for an
// access of length bytes. It gives EINVAL for a negative offset and EFBIG
// when the end of the access does not fit in int64.
func (d *Device) physical(off int64, length int) (int64, error) {
	if off < 0 || length < 0 {
		return 0, unix.EINVAL
	}
	if off > math.MaxInt64-d.base || int64(length) > math.MaxInt64-d.base-off {
		return 0, unix.EFBIG
	}
	return d.base + off, nil
}

// ReadAt reads len(p) bytes at off. It follows the io.ReaderAt contract.
func (d *Device) ReadAt(p []byte, off int64) (int, error) {
	at, err := d.physical(off, len(p))
	if err != nil {
		return 0, err
	}
	return d.file.ReadAt(p, at)
}

// ReadResult returns a FUSE read result for size bytes at off. The kernel
// splices the data from the device, and falls back to pread.
func (d *Device) ReadResult(off int64, size int) (fuse.ReadResult, error) {
	at, err := d.physical(off, size)
	if err != nil {
		return nil, err
	}
	return fuse.ReadResultFd(uintptr(d.fd), at, size), nil
}

// WriteAt writes all of p at off. It retries short writes and EINTR, and
// returns the errno of the failed pwrite as a unix.Errno.
func (d *Device) WriteAt(p []byte, off int64) (int, error) {
	at, err := d.physical(off, len(p))
	if err != nil {
		return 0, err
	}
	written := 0
	for written < len(p) {
		n, err := unix.Pwrite(d.fd, p[written:], at+int64(written))
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return written, err
		}
		if n == 0 {
			return written, io.ErrShortWrite
		}
		written += n
	}
	return written, nil
}

// Sync flushes written data to stable storage. For a block device this also
// sends a cache flush to the disk. After one sync failed, every later Sync
// still syncs but returns that first error.
func (d *Device) Sync() error {
	err := d.fsync(d.fd)
	for errors.Is(err, unix.EINTR) {
		err = d.fsync(d.fd)
	}
	d.syncMu.Lock()
	defer d.syncMu.Unlock()
	if d.syncErr == nil {
		d.syncErr = err
	}
	return d.syncErr
}

// Close closes the device. It does not sync.
func (d *Device) Close() error {
	return d.file.Close()
}
