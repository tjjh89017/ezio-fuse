// SPDX-License-Identifier: GPL-2.0-or-later

package filesystem

import (
	"context"
	"sync/atomic"
	"syscall"

	"github.com/hanwen/go-fuse/v2/fs"
	"github.com/hanwen/go-fuse/v2/fuse"
	"golang.org/x/sys/unix"
)

// fileNode is the file whose data starts at byte off of the served area.
// Physical offset = off + file offset.
//
// Clients use byte ranges of different files that do not overlap, so the
// data path takes no lock. A name has no length, so this cannot be checked.
type fileNode struct {
	fs.Inode
	filesystem *FS
	off        int64
	size       *atomic.Int64
}

var (
	_ fs.NodeGetattrer = (*fileNode)(nil)
	_ fs.NodeSetattrer = (*fileNode)(nil)
	_ fs.NodeOpener    = (*fileNode)(nil)
	_ fs.NodeReader    = (*fileNode)(nil)
	_ fs.NodeWriter    = (*fileNode)(nil)
	_ fs.NodeFsyncer   = (*fileNode)(nil)
	_ fs.NodeAllocater = (*fileNode)(nil)
	_ fs.NodeStatfser  = (*fileNode)(nil)
	_ fs.NodeAccesser  = (*fileNode)(nil)
)

func (n *fileNode) Getattr(_ context.Context, _ fs.FileHandle, out *fuse.AttrOut) syscall.Errno {
	n.filesystem.fileAttributes(n.off, n.size.Load(), &out.Attr)
	return 0
}

// Setattr records the virtual size and ignores every other attribute.
func (n *fileNode) Setattr(_ context.Context, _ fs.FileHandle, in *fuse.SetAttrIn, out *fuse.AttrOut) syscall.Errno {
	size, hasSize := in.GetSize()
	if n.filesystem.readOnly {
		// A seeder may set the torrent size, which only hides the tail of
		// this inode. Size 0 would hide all data and serves only a writer.
		if !hasSize || size == 0 {
			return syscall.EROFS
		}
	}
	if hasSize {
		// The disk is not zeroed: the client writes each byte that matters,
		// so zeros would be written one time too many. The size is kept,
		// because i_size stops mmap writeback past the extent end, and stat
		// must show the size that the client set.
		newSize, ok := toInt64(size)
		if !ok || newSize > n.filesystem.limit(n.off) {
			return syscall.EFBIG
		}
		n.size.Store(newSize)
	}
	// Mode, owner and times: the file is only a range of the disk, so there
	// is no place to store them. The reply shows the unchanged attributes.
	n.filesystem.fileAttributes(n.off, n.size.Load(), &out.Attr)
	return 0
}

// Open keeps the page cache: the daemon is the only writer. A read-only
// mount allows O_RDWR too, because each write fails with EROFS later.
func (n *fileNode) Open(context.Context, uint32) (fs.FileHandle, uint32, syscall.Errno) {
	return nil, fuse.FOPEN_KEEP_CACHE, 0
}

// Read clamps to the virtual size and fills dest completely. The kernel
// takes a short reply as the end of the file and shrinks its file size, so
// Read does not use go-fuse splice: on a short splice, which a pipe without
// space for one more page gives at an offset that is not page aligned,
// go-fuse sends the short reply.
func (n *fileNode) Read(_ context.Context, _ fs.FileHandle, dest []byte, off int64) (fuse.ReadResult, syscall.Errno) {
	if off < 0 {
		return nil, syscall.EINVAL
	}
	size := min(n.size.Load(), n.filesystem.limit(n.off))
	if off >= size {
		return fuse.ReadResultData(nil), 0
	}
	count := min(int64(len(dest)), size-off)
	// ReadAt fills dest or fails. io.EOF means that the backing file shrank
	// below the device size; it gives EIO, because a short reply would end
	// the file for the kernel.
	read, err := n.filesystem.device.ReadAt(dest[:count], n.off+off)
	if err != nil {
		return nil, toErrno(err)
	}
	return fuse.ReadResultData(dest[:read]), 0
}

// Write rejects a write that crosses the device end with ENOSPC before it
// writes any byte. A write past the virtual size grows it.
func (n *fileNode) Write(_ context.Context, _ fs.FileHandle, data []byte, off int64) (uint32, syscall.Errno) {
	if n.filesystem.readOnly {
		return 0, syscall.EROFS
	}
	if off < 0 {
		return 0, syscall.EINVAL
	}
	end, ok := addInt64(off, int64(len(data)))
	if !ok {
		return 0, syscall.ENOSPC
	}
	if end > n.filesystem.limit(n.off) {
		return 0, syscall.ENOSPC
	}
	written, err := n.filesystem.device.WriteAt(data, n.off+off)
	if err != nil {
		return 0, toErrno(err)
	}
	growSize(n.size, end)
	return uint32(written), 0
}

func (n *fileNode) Fsync(context.Context, fs.FileHandle, uint32) syscall.Errno {
	return toErrno(n.filesystem.device.Sync())
}

// Allocate accepts mode 0 and KEEP_SIZE inside the device and never writes.
func (n *fileNode) Allocate(_ context.Context, _ fs.FileHandle, off, size uint64, mode uint32) syscall.Errno {
	if n.filesystem.readOnly {
		return syscall.EROFS
	}
	// Punch hole and zero range would promise zeros, which are not written.
	if mode&^unix.FALLOC_FL_KEEP_SIZE != 0 {
		return syscall.EOPNOTSUPP
	}
	start, startOK := toInt64(off)
	length, lengthOK := toInt64(size)
	end, endOK := addInt64(start, length)
	if !startOK || !lengthOK || !endOK || end > n.filesystem.limit(n.off) {
		return syscall.ENOSPC
	}
	// The space always exists on the disk, so there is nothing to reserve.
	// Mode 0 can only grow the virtual size.
	if mode == 0 {
		growSize(n.size, end)
	}
	return 0
}

func (n *fileNode) Statfs(_ context.Context, out *fuse.StatfsOut) syscall.Errno {
	n.filesystem.statfs(out)
	return 0
}

func (n *fileNode) Access(_ context.Context, mask uint32) syscall.Errno {
	return n.filesystem.access(mask, false)
}
