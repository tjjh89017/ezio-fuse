// SPDX-License-Identifier: GPL-2.0-or-later

package filesystem

import (
	"context"
	"syscall"

	"github.com/hanwen/go-fuse/v2/fs"
	"github.com/hanwen/go-fuse/v2/fuse"
)

// rootNode is the only directory. On a read-only mount every valid name
// below the device size exists, and the directory lists nothing. On a
// read-write mount it holds the files that a client created.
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
	var file *fileState
	if r.filesystem.readOnly {
		file = r.filesystem.readOnlyFile(off)
	} else if file = r.filesystem.createdFile(off); file == nil {
		return nil, syscall.ENOENT
	}
	r.filesystem.fileAttributes(off, file.size.Load(), &out.Attr)
	return r.filesystem.newFile(ctx, &r.Inode, file), 0
}

// Create adds an empty file. A file that exists under another spelling is
// opened, as open(2) does without O_EXCL.
func (r *rootNode) Create(
	ctx context.Context, name string, flags, _ uint32, out *fuse.EntryOut,
) (*fs.Inode, fs.FileHandle, uint32, syscall.Errno) {
	off, errno := r.filesystem.resolve(name)
	if errno == syscall.ENOENT {
		r.filesystem.warnRefusedName(name)
		errno = syscall.EINVAL
	}
	if r.filesystem.readOnly {
		return nil, nil, 0, syscall.EROFS
	}
	if errno != 0 {
		return nil, nil, 0, errno
	}
	file, existed := r.filesystem.create(off, name)
	if existed {
		if flags&syscall.O_EXCL != 0 {
			return nil, nil, 0, syscall.EEXIST
		}
		// The kernel skips O_TRUNC for a file that create returned.
		if flags&syscall.O_TRUNC != 0 {
			file.size.Store(0)
		}
	}
	r.filesystem.fileAttributes(off, file.size.Load(), &out.Attr)
	return r.filesystem.newFile(ctx, &r.Inode, file), nil, fuse.FOPEN_KEEP_CACHE, 0
}

// Readdir lists the created files in offset order. A read-only mount lists
// nothing: it does not know which offsets a client uses.
func (r *rootNode) Readdir(context.Context) (fs.DirStream, syscall.Errno) {
	files := r.filesystem.createdFiles()
	entries := make([]fuse.DirEntry, 0, len(files))
	for _, file := range files {
		entries = append(entries, fuse.DirEntry{
			Name: file.name,
			Mode: syscall.S_IFREG,
			Ino:  fileInode(file.off),
		})
	}
	return fs.NewListDirStream(entries), 0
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

// Unlink removes the file from the table. It must be defined: the go-fuse
// default reports success.
func (r *rootNode) Unlink(_ context.Context, name string) syscall.Errno {
	if r.filesystem.readOnly {
		return syscall.EROFS
	}
	off, errno := r.filesystem.resolve(name)
	if errno != 0 {
		return errno
	}
	// The name is really gone, for every spelling; the disk blocks stay.
	// An open handle keeps its own state, so it works on as POSIX expects.
	if !r.filesystem.remove(off) {
		return syscall.ENOENT
	}
	return 0
}

// Rmdir must be defined: the go-fuse default reports success.
func (r *rootNode) Rmdir(context.Context, string) syscall.Errno {
	// Success would tell the client that a directory is gone, which is
	// false: there are no directories.
	return r.filesystem.deny()
}

func (r *rootNode) Rename(context.Context, string, fs.InodeEmbedder, string, uint32) syscall.Errno {
	// A name is an offset, so a file cannot move to another name; success
	// would tell the client that it did.
	return r.filesystem.deny()
}
