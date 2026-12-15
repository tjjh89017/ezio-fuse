// SPDX-License-Identifier: GPL-2.0-or-later

// Package filesystem shows a block device as a flat directory of files. The
// name of each file is a hex byte offset on the device, and the file data
// starts at that offset.
package filesystem

import (
	"context"
	"errors"
	"math"
	"os"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/hanwen/go-fuse/v2/fs"
	"github.com/hanwen/go-fuse/v2/fuse"
	"golang.org/x/sys/unix"

	"github.com/tjjh89017/ezio-fuse/internal/blockdev"
)

const (
	// The daemon is the only writer, so the kernel can keep entries and
	// attributes for a long time.
	cacheTimeout = 24 * time.Hour

	// Inode 0 is invalid and inode 1 is the root, so file inodes start at 2.
	firstFileInode = 2

	blockSize = 4096
)

// Config selects the mount behavior.
type Config struct {
	ReadOnly   bool
	AllowOther bool
	Debug      bool
}

// FS holds the state that outlives the kernel inodes: the device and the
// virtual size of each file that was resized.
type FS struct {
	device   *blockdev.Device
	config   Config
	readOnly bool
	uid      uint32
	gid      uint32
	// fixedTime is every file time. The mtime never changes, so the kernel
	// never drops its page cache.
	fixedTime time.Time

	// root is the mounted root directory.
	root *rootNode

	// sizes maps an offset to its *atomic.Int64 virtual size. An entry is
	// never removed, so every node of one offset shares one size, also after
	// the kernel forgets the inode.
	sizes sync.Map
}

// New returns the filesystem for device. It is read-only when config asks
// for it or when device was opened read-only, and then rejects each change
// with EROFS.
func New(device *blockdev.Device, config Config) *FS {
	return &FS{
		device:    device,
		config:    config,
		readOnly:  config.ReadOnly || !device.Writable(),
		uid:       uint32(os.Getuid()),
		gid:       uint32(os.Getgid()),
		fixedTime: time.Now(),
	}
}

// Mount mounts f on mountpoint and returns when the mount is ready. The
// caller must call Wait or Unmount on the returned server.
func (f *FS) Mount(mountpoint string) (*fuse.Server, error) {
	timeout := cacheTimeout
	options := &fs.Options{
		MountOptions: fuse.MountOptions{
			AllowOther: f.config.AllowOther,
			FsName:     f.device.Path(),
			Name:       "ezio-fuse",
			// Large requests; go-fuse also uses this value as max_read.
			MaxWrite: fuse.MAX_KERNEL_WRITE,
			// No xattrs saves a getxattr round trip on each write.
			DisableXAttrs: true,
			// Mount directly when root, else fall back to fusermount.
			DirectMount: true,
			Debug:       f.config.Debug,
		},
		EntryTimeout:    &timeout,
		AttrTimeout:     &timeout,
		NegativeTimeout: &timeout,
		UID:             f.uid,
		GID:             f.gid,
	}
	if f.readOnly {
		options.Options = []string{"ro"}
		options.DirectMountFlags = syscall.MS_NOSUID | syscall.MS_NODEV | syscall.MS_RDONLY
	}
	f.root = &rootNode{filesystem: f}
	return fs.Mount(mountpoint, f.root, options)
}

// deny is the error for a change that the filesystem never allows.
func (f *FS) deny() syscall.Errno {
	if f.readOnly {
		return syscall.EROFS
	}
	return syscall.EPERM
}

// resolve maps a file name to its offset. A malformed name gives ENOENT,
// and an offset that is not on the device gives ENXIO.
func (f *FS) resolve(name string) (int64, syscall.Errno) {
	off, err := parseName(name)
	switch {
	case errors.Is(err, errMalformed):
		return 0, syscall.ENOENT
	case err != nil, off >= f.device.Size():
		return 0, syscall.ENXIO
	}
	return off, 0
}

// limit is the largest size of the file at off: it ends at the device end.
func (f *FS) limit(off int64) int64 {
	return f.device.Size() - off
}

// sizeOf returns the shared virtual size of the file at off. It starts at
// the default size, device size - offset.
func (f *FS) sizeOf(off int64) *atomic.Int64 {
	if size, ok := f.sizes.Load(off); ok {
		return size.(*atomic.Int64)
	}
	fresh := new(atomic.Int64)
	fresh.Store(f.limit(off))
	size, _ := f.sizes.LoadOrStore(off, fresh)
	return size.(*atomic.Int64)
}

// growSize raises size to end, and never lowers it.
func growSize(size *atomic.Int64, end int64) {
	for {
		current := size.Load()
		if end <= current || size.CompareAndSwap(current, end) {
			return
		}
	}
}

// node returns a file node for off. Nodes of one offset share the size.
func (f *FS) node(off int64) *fileNode {
	return &fileNode{filesystem: f, off: off, size: f.sizeOf(off)}
}

func (f *FS) fileAttributes(off, virtualSize int64, attr *fuse.Attr) {
	size := uint64(virtualSize)
	permission := uint32(0o666)
	if f.readOnly {
		permission = 0o444
	}
	attr.Ino = fileInode(off)
	attr.Mode = syscall.S_IFREG | permission
	attr.Nlink = 1
	attr.Size = size
	attr.Blocks = (size + 511) / 512
	attr.Blksize = blockSize
	f.commonAttributes(attr)
}

func (f *FS) commonAttributes(attr *fuse.Attr) {
	attr.SetTimes(&f.fixedTime, &f.fixedTime, &f.fixedTime)
	attr.Owner = fuse.Owner{Uid: f.uid, Gid: f.gid}
}

func (f *FS) statfs(out *fuse.StatfsOut) {
	size := uint64(f.device.Size())
	unit := uint64(1)
	for _, candidate := range []uint64{blockSize, 512} {
		if size%candidate == 0 {
			unit = candidate
			break
		}
	}
	out.Bsize = uint32(unit)
	out.Frsize = uint32(unit)
	out.Blocks = size / unit
	out.Bfree = out.Blocks
	out.Bavail = out.Blocks
	out.NameLen = 255
}

// access allows every caller, because the kernel does not check
// permissions without default_permissions and every user of the mount may
// read and write. A regular file is never executable.
func (f *FS) access(mask uint32, isDirectory bool) syscall.Errno {
	if mask&unix.W_OK != 0 && f.readOnly {
		return syscall.EROFS
	}
	if mask&unix.X_OK != 0 && !isDirectory {
		return syscall.EACCES
	}
	return 0
}

func fileInode(off int64) uint64 {
	return uint64(off) + firstFileInode
}

func toInt64(v uint64) (int64, bool) {
	if v > math.MaxInt64 {
		return 0, false
	}
	return int64(v), true
}

// toErrno returns the errno inside err, or EIO when err has none.
func toErrno(err error) syscall.Errno {
	if err == nil {
		return 0
	}
	if errno, ok := errors.AsType[syscall.Errno](err); ok {
		return errno
	}
	return syscall.EIO
}

func (f *FS) newFile(ctx context.Context, parent *fs.Inode, off int64) *fs.Inode {
	return parent.NewInode(ctx, f.node(off), fs.StableAttr{
		Mode: syscall.S_IFREG,
		Ino:  fileInode(off),
	})
}
