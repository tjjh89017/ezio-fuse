#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""File operations on an ezio-fuse mount, checked against the contract.

fsops.py ro MOUNT DEVICE           checks of a read-only mount
fsops.py rw MOUNT DEVICE STATE     checks of a read-write mount; the
                                   writes are recorded in STATE (JSON)
fsops.py check-dev DEVICE BEFORE STATE
                                   the device equals BEFORE plus the writes
"""
import errno
import json
import os
import sys

FAILS = []


def dev_size(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        return os.lseek(fd, 0, os.SEEK_END)
    finally:
        os.close(fd)


def pread_dev(path, off, n):
    with open(path, 'rb') as f:
        f.seek(off)
        return f.read(n)


def check(cond, what):
    print(('ok    ' if cond else 'FAIL  ') + what)
    if not cond:
        FAILS.append(what)


def expect_errno(code, what, fn, *args):
    try:
        fn(*args)
    except OSError as e:
        check(e.errno == code, '%s -> %s (got %s)' % (
            what, errno.errorcode[code], errno.errorcode.get(e.errno, e.errno)))
        return
    check(False, '%s -> %s (got success)' % (what, errno.errorcode[code]))


def open_close(path, flags):
    os.close(os.open(path, flags, 0o644))


def pwrite_at(path, data, off):
    fd = os.open(path, os.O_WRONLY)
    try:
        return os.pwrite(fd, data, off)
    finally:
        os.close(fd)


def common(mnt, dev, size):
    """Checks that hold in both modes."""
    check(os.listdir(mnt) == [], 'the root lists no entry')
    for name in ('0', '00000000', '0' * 32):
        st = os.stat(os.path.join(mnt, name))
        check(st.st_size == size, 'size of %s is the device size %d (got %d)'
              % (name, size, st.st_size))
    st = os.stat(os.path.join(mnt, '1000'))
    check(st.st_size == size - 0x1000, 'size of 1000 is device size - 0x1000')
    last = '%x' % (size - 1)
    check(os.stat(os.path.join(mnt, last)).st_size == 1, 'size of %s is 1' % last)
    with open(os.path.join(mnt, '%032x' % 0x1000), 'rb') as f:
        got = f.read(65536)
    check(got == pread_dev(dev, 0x1000, 65536), 'read of 32 digit name 1000 matches the device')
    with open(os.path.join(mnt, '3'), 'rb') as f:
        f.seek(0x10000 - 3)
        got = f.read(4096)
    check(got == pread_dev(dev, 0x10000, 4096), 'unaligned read matches the device')
    for name in ('zz', '0.part', '1000.tmp', '-1'):
        expect_errno(errno.ENOENT, 'stat of malformed name %s' % name,
                     os.stat, os.path.join(mnt, name))
    for off in (size, size + 4096, size << 4):
        name = '%x' % off
        expect_errno(errno.ENXIO, 'stat of %s at or past the device end' % name,
                     os.stat, os.path.join(mnt, name))
        expect_errno(errno.ENXIO, 'open of %s at or past the device end' % name,
                     open_close, os.path.join(mnt, name), os.O_RDONLY)


def cmd_ro(mnt, dev):
    size = dev_size(dev)
    common(mnt, dev, size)
    p = os.path.join(mnt, '1000')
    expect_errno(errno.EROFS, 'open for write', open_close, p, os.O_WRONLY)
    expect_errno(errno.EROFS, 'open for read and write', open_close, p, os.O_RDWR)
    expect_errno(errno.EROFS, 'truncate', os.truncate, p, 10)
    expect_errno(errno.EROFS, 'create', open_close, os.path.join(mnt, '2000'),
                 os.O_WRONLY | os.O_CREAT)
    expect_errno(errno.EROFS, 'chmod', os.chmod, p, 0o600)
    expect_errno(errno.EROFS, 'chown', os.chown, p, 0, 0)
    expect_errno(errno.EROFS, 'utimens', os.utime, p, (1, 1))


def cmd_rw(mnt, dev, state):
    """A read-write mount starts empty; files exist once created."""
    size = dev_size(dev)
    check(os.listdir(mnt) == [], 'the root of a new read-write mount lists no entry')
    for name in ('0', '1000', '0' * 32):
        expect_errno(errno.ENOENT, 'stat of %s before create' % name,
                     os.stat, os.path.join(mnt, name))
    for name in ('zz', '0.part'):
        expect_errno(errno.ENOENT, 'stat of malformed name %s' % name,
                     os.stat, os.path.join(mnt, name))
    writes = []

    def put(name, data, off=0):
        fd = os.open(os.path.join(mnt, name), os.O_WRONLY | os.O_CREAT, 0o644)
        try:
            n = os.pwrite(fd, data, off)
        finally:
            os.close(fd)
        check(n == len(data), 'write of %d bytes to %s at %d' % (len(data), name, off))
        writes.append((int(name, 16) + off, data.hex()))

    put('100000', os.urandom(1 << 20))
    check(os.stat(os.path.join(mnt, '100000')).st_size == 1 << 20,
          'size after create and write is the written length')
    put('%032x' % 0x300123, os.urandom(4097))
    check(os.stat(os.path.join(mnt, '300123')).st_size == 4097,
          'names with the same value are one file')
    put('5', os.urandom(100), 0x7000)
    put('%x' % (size - 512), os.urandom(512))

    # A range that nobody wrote reads the old disk data.
    g = os.path.join(mnt, 'a00000')
    open_close(g, os.O_WRONLY | os.O_CREAT)
    check(os.stat(g).st_size == 0, 'create gives size 0')
    os.truncate(g, 8192)
    check(os.stat(g).st_size == 8192, 'truncate grows a created file')
    with open(g, 'rb') as f:
        got = f.read()
    check(got == pread_dev(dev, 0xa00000, 8192), 'unwritten range reads the old disk data')

    p = os.path.join(mnt, '%x' % (size - 4096))
    open_close(p, os.O_WRONLY | os.O_CREAT)
    expect_errno(errno.ENOSPC, 'write past the device end', pwrite_at, p, b'x' * 512, 4096)
    expect_errno(errno.EFBIG, 'truncate past the device end', os.truncate, p, 8192)
    os.truncate(p, 100)
    check(os.stat(p).st_size == 100, 'truncate sets the size to 100')
    for off in (size, size + 4096):
        expect_errno(errno.ENXIO, 'create at or past the device end %x' % off, open_close,
                     os.path.join(mnt, '%x' % off), os.O_WRONLY | os.O_CREAT)

    expect_errno(errno.EEXIST, 'create with O_EXCL of a created file', open_close,
                 os.path.join(mnt, '100000'), os.O_WRONLY | os.O_CREAT | os.O_EXCL)
    expect_errno(errno.EINVAL, 'create of malformed name zz', open_close,
                 os.path.join(mnt, 'zz'), os.O_WRONLY | os.O_CREAT)
    expect_errno(errno.EINVAL, 'create of malformed name 0.part', open_close,
                 os.path.join(mnt, '0.part'), os.O_WRONLY | os.O_CREAT)
    q = os.path.join(mnt, '200000')
    open_close(q, os.O_WRONLY | os.O_CREAT)
    expect_errno(errno.EPERM, 'rename', os.rename, q, os.path.join(mnt, '300000'))
    expect_errno(errno.EPERM, 'link', os.link, q, os.path.join(mnt, '400001'))
    expect_errno(errno.EPERM, 'mkdir', os.mkdir, os.path.join(mnt, '400000'))
    # Clients set modes and times on their files; these succeed and change nothing.
    os.chmod(q, 0o600)
    os.chown(q, 0, 0)
    os.utime(q, (1, 1))
    check(True, 'chmod, chown and utimens succeed')
    want = {'100000', '%032x' % 0x300123, '5', '%x' % (size - 512), 'a00000',
            '%x' % (size - 4096), '200000'}
    names = set(os.listdir(mnt))
    check(len(names) == len(want), 'the root lists the %d created files (got %s)'
          % (len(want), sorted(names)))
    os.unlink(q)
    check('200000' not in os.listdir(mnt), 'unlink removes the entry')
    expect_errno(errno.ENOENT, 'stat after unlink', os.stat, q)
    with open(state, 'w') as f:
        json.dump(writes, f)


def cmd_check_dev(dev, before, state):
    with open(state) as f:
        writes = json.load(f)
    with open(before, 'rb') as f:
        want = bytearray(f.read())
    for off, hexdata in writes:
        data = bytes.fromhex(hexdata)
        want[off:off + len(data)] = data
    with open(dev, 'rb') as f:
        got = f.read()
    check(len(got) == len(want), 'device size is unchanged')
    if got != want:
        first = next(i for i in range(min(len(got), len(want))) if got[i] != want[i])
        check(False, 'device content: first difference at 0x%x' % first)
    else:
        check(True, 'device holds the %d writes and no other change' % len(writes))


def main():
    cmd = sys.argv[1]
    if cmd == 'ro':
        cmd_ro(*sys.argv[2:4])
    elif cmd == 'rw':
        cmd_rw(*sys.argv[2:5])
    elif cmd == 'check-dev':
        cmd_check_dev(*sys.argv[2:5])
    else:
        sys.exit('unknown command: %s' % cmd)
    if FAILS:
        print('%d check(s) failed' % len(FAILS))
        sys.exit(1)


if __name__ == '__main__':
    main()
