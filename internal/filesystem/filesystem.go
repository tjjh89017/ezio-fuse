// SPDX-License-Identifier: GPL-2.0-or-later

// Package filesystem shows a block device as a flat directory of files. The
// name of each file is a hex byte offset on the device, and the file data
// starts at that offset.
package filesystem

import (
	"cmp"
	"context"
	"errors"
	"maps"
	"math"
	"os"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/hanwen/go-fuse/v2/fs"
	"github.com/hanwen/go-fuse/v2/fuse"
	"github.com/rs/zerolog"
	"golang.org/x/sys/unix"

	"github.com/tjjh89017/ezio-fuse/internal/blockdev"
)

const (
	// The daemon is the only writer, so the kernel can keep attributes, and
	// on a read-only mount also entries, for a long time.
	cacheTimeout = 24 * time.Hour

	// Inode 0 is invalid and inode 1 is the root, so file inodes start at 2.
	firstFileInode = 2

	blockSize = 4096

	// maxWarnedNames bounds the memory for refused names.
	maxWarnedNames = 1024
)

// Config selects the mount behavior.
type Config struct {
	ReadOnly   bool
	AllowOther bool
	Debug      bool
	// Logger gets the warnings. The zero value logs nothing.
	Logger zerolog.Logger
}

// FS holds the device and, on a read-write mount, the files that a client
// created. Both outlive the kernel inodes.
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

	// mu guards files and generation, not the file data.
	mu sync.Mutex
	// files maps an offset to the file that a client created there. It is
	// used only on a read-write mount and is gone at unmount.
	files map[int64]*fileState
	// generation numbers the created files, so that a file created again
	// after an unlink is a new kernel inode, without the old page cache.
	generation uint64
	// warned holds the refused names that were logged, so that a client
	// that retries does not flood the log. It is cleared when full.
	warned map[string]struct{}
}

// fileState is one file. Every node of the file holds the same state, so
// Read and Write use it without a lock.
type fileState struct {
	off int64
	// name is the spelling that the client used at create.
	name       string
	generation uint64
	size       atomic.Int64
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
		files:     make(map[int64]*fileState),
		warned:    make(map[string]struct{}),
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
			// Mount directly when root, else fall back to fusermount. Both
			// paths get nosuid and nodev.
			DirectMount: true,
			Options:     []string{"nosuid", "nodev"},
			Debug:       f.config.Debug,
		},
		AttrTimeout: &timeout,
		UID:         f.uid,
		GID:         f.gid,
	}
	if f.readOnly {
		// The names never change, so the kernel can keep every entry.
		options.EntryTimeout = &timeout
		options.NegativeTimeout = &timeout
		// No ro mount option: the kernel would refuse O_RDWR, and a seeder
		// such as Transmission opens O_RDWR to set the file size. The daemon
		// refuses each change, and the device fd is O_RDONLY.
	} else {
		// Create and unlink change names, and one unlink removes every
		// spelling of an offset, so the kernel must ask each time.
		zero := time.Duration(0)
		options.EntryTimeout = &zero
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

// warnRefusedName logs a create of a malformed name, once for each name.
// It tells the user why a client with partial file names fails.
func (f *FS) warnRefusedName(name string) {
	f.mu.Lock()
	_, seen := f.warned[name]
	if !seen {
		if len(f.warned) >= maxWarnedNames {
			clear(f.warned)
		}
		f.warned[name] = struct{}{}
	}
	f.mu.Unlock()
	if !seen {
		f.config.Logger.Warn().Str("name", strconv.Quote(name)).
			Msg("create refused: the name is not a hex offset; turn off partial file names in the client")
	}
}

// readOnlyFile returns the file at off on a read-only mount: it ends at the
// device end and never changes.
func (f *FS) readOnlyFile(off int64) *fileState {
	file := &fileState{off: off}
	file.size.Store(f.limit(off))
	return file
}

// createdFile returns the file that a client created at off, or nil.
func (f *FS) createdFile(off int64) *fileState {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.files[off]
}

// create adds an empty file at off. When a file exists there already, it
// returns that file and true.
func (f *FS) create(off int64, name string) (*fileState, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if file, ok := f.files[off]; ok {
		return file, true
	}
	f.generation++
	file := &fileState{off: off, name: name, generation: f.generation}
	f.files[off] = file
	return file, false
}

// remove drops the file at off from the table and reports if it was there.
func (f *FS) remove(off int64) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	_, ok := f.files[off]
	delete(f.files, off)
	return ok
}

// createdFiles returns the created files in offset order.
func (f *FS) createdFiles() []*fileState {
	f.mu.Lock()
	defer f.mu.Unlock()
	files := slices.Collect(maps.Values(f.files))
	slices.SortFunc(files, func(a, b *fileState) int { return cmp.Compare(a.off, b.off) })
	return files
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

// node returns a file node for file.
func (f *FS) node(file *fileState) *fileNode {
	return &fileNode{filesystem: f, off: file.off, size: &file.size}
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

// newFile returns the inode of file. The generation makes a file that was
// created again a new inode, while all spellings of one file share one.
func (f *FS) newFile(ctx context.Context, parent *fs.Inode, file *fileState) *fs.Inode {
	return parent.NewInode(ctx, f.node(file), fs.StableAttr{
		Mode: syscall.S_IFREG,
		Ino:  fileInode(file.off),
		Gen:  file.generation,
	})
}
