// SPDX-License-Identifier: GPL-2.0-or-later

package filesystem

import (
	"context"
	"syscall"

	"github.com/hanwen/go-fuse/v2/fs"
	"github.com/hanwen/go-fuse/v2/fuse"
)

// rootNode is the only directory. Every valid name below the device size
// exists in it, but it lists no entries.
type rootNode struct {
	fs.Inode
	filesystem *FS
}

var (
	_ fs.NodeLookuper  = (*rootNode)(nil)
	_ fs.NodeCreater   = (*rootNode)(nil)
	_ fs.NodeReaddirer = (*rootNode)(nil)
	_ fs.NodeGetattrer = (*rootNode)(nil)
	_ fs.NodeSetattrer = (*rootNode)(nil)
	_ fs.NodeStatfser  = (*rootNode)(nil)
	_ fs.NodeAccesser  = (*rootNode)(nil)
	_ fs.NodeMkdirer   = (*rootNode)(nil)
	_ fs.NodeMknoder   = (*rootNode)(nil)
	_ fs.NodeSymlinker = (*rootNode)(nil)
	_ fs.NodeLinker    = (*rootNode)(nil)
	_ fs.NodeUnlinker  = (*rootNode)(nil)
	_ fs.NodeRmdirer   = (*rootNode)(nil)
	_ fs.NodeRenamer   = (*rootNode)(nil)
)

// Lookup gives every name with the same value the same inode, so aliases
// such as 0 and 0000 share one page cache.
func (r *rootNode) Lookup(ctx context.Context, name string, out *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	off, errno := r.filesystem.resolve(name)
	if errno != 0 {
		return nil, errno
	}
	r.filesystem.fileAttributes(off, r.filesystem.sizeOf(off).Load(), &out.Attr)
	return r.filesystem.newFile(ctx, &r.Inode, off), 0
}

// Create is reached only for a name that lookup did not find, so it opens
// the existing file for a valid name and rejects a malformed name.
func (r *rootNode) Create(
	ctx context.Context, name string, flags, _ uint32, out *fuse.EntryOut,
) (*fs.Inode, fs.FileHandle, uint32, syscall.Errno) {
	if r.filesystem.readOnly {
		return nil, nil, 0, syscall.EROFS
	}
	off, errno := r.filesystem.resolve(name)
	if errno == syscall.ENOENT {
		return nil, nil, 0, syscall.EINVAL
	}
	if errno != 0 {
		return nil, nil, 0, errno
	}
	if flags&syscall.O_EXCL != 0 {
		return nil, nil, 0, syscall.EEXIST
	}
	// The kernel skips O_TRUNC for a file that create returned.
	size := r.filesystem.sizeOf(off)
	if flags&syscall.O_TRUNC != 0 {
		size.Store(0)
	}
	r.filesystem.fileAttributes(off, size.Load(), &out.Attr)
	return r.filesystem.newFile(ctx, &r.Inode, off), nil, fuse.FOPEN_KEEP_CACHE, 0
}

// Readdir lists nothing: the filesystem does not know which offsets a
// client uses.
func (r *rootNode) Readdir(context.Context) (fs.DirStream, syscall.Errno) {
	return fs.NewListDirStream(nil), 0
}

func (r *rootNode) Getattr(_ context.Context, _ fs.FileHandle, out *fuse.AttrOut) syscall.Errno {
	permission := uint32(0o777)
	if r.filesystem.readOnly {
		permission = 0o555
	}
	out.Mode = syscall.S_IFDIR | permission
	out.Nlink = 2
	r.filesystem.commonAttributes(&out.Attr)
	return 0
}

func (r *rootNode) Setattr(ctx context.Context, fh fs.FileHandle, _ *fuse.SetAttrIn, out *fuse.AttrOut) syscall.Errno {
	if r.filesystem.readOnly {
		return syscall.EROFS
	}
	// The directory is not stored anywhere, so there is no place to keep a
	// mode, owner or time. The reply shows the unchanged attributes.
	return r.Getattr(ctx, fh, out)
}

func (r *rootNode) Statfs(_ context.Context, out *fuse.StatfsOut) syscall.Errno {
	r.filesystem.statfs(out)
	return 0
}

func (r *rootNode) Access(_ context.Context, mask uint32) syscall.Errno {
	return r.filesystem.access(mask, true)
}

func (r *rootNode) Mkdir(context.Context, string, uint32, *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	// Success would tell the client that a new name exists, which is false:
	// the directory holds only offset names.
	return nil, r.filesystem.deny()
}

func (r *rootNode) Mknod(context.Context, string, uint32, uint32, *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	// Success would tell the client that a new name exists, which is false:
	// the directory holds only offset names.
	return nil, r.filesystem.deny()
}

func (r *rootNode) Symlink(context.Context, string, string, *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	// Success would tell the client that a new name exists, which is false:
	// the directory holds only offset names.
	return nil, r.filesystem.deny()
}

func (r *rootNode) Link(context.Context, fs.InodeEmbedder, string, *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	// Success would tell the client that a new name exists, which is false:
	// the directory holds only offset names.
	return nil, r.filesystem.deny()
}

// Unlink must be defined: the go-fuse default reports success.
func (r *rootNode) Unlink(context.Context, string) syscall.Errno {
	// Success would tell the client that the name is gone or changed,
	// which is false: every valid name always exists.
	return r.filesystem.deny()
}

// Rmdir must be defined: the go-fuse default reports success.
func (r *rootNode) Rmdir(context.Context, string) syscall.Errno {
	// Success would tell the client that the name is gone or changed,
	// which is false: every valid name always exists.
	return r.filesystem.deny()
}

func (r *rootNode) Rename(context.Context, string, fs.InodeEmbedder, string, uint32) syscall.Errno {
	// Success would tell the client that the name is gone or changed,
	// which is false: every valid name always exists.
	return r.filesystem.deny()
}
