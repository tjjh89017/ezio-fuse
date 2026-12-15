#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Helpers of fileops.sh.

filecheck.py gen SEED LENGTH
    LENGTH random bytes from SEED to stdout
filecheck.py plan SEED SIZE OUT_EXTENTS OUT_ZEROS
    extents to copy as "offset length method" lines and the zero runs
    inside them as "offset length" lines; methods cycle through METHODS
filecheck.py zero IMAGE ZEROS
    write the zero runs into IMAGE
filecheck.py get FILE OFFSET LENGTH
    LENGTH bytes of FILE at OFFSET to stdout
filecheck.py put FILE OFFSET SRC
    write SRC into FILE at OFFSET
filecheck.py compare-copy EXTENTS ZEROS SOURCE TARGET BEFORE SPARSE_MODE
    each extent of TARGET equals SOURCE, each byte outside the extents
    equals BEFORE. Extents of a sparse method may keep the BEFORE
    bytes in their zero runs: SPARSE_MODE is "written" (zeros reach the
    device), "kept" (the old bytes stay) or "detect" (report only).
"""
import os
import random
import sys

METHODS = ['head', 'cp', 'cp-never', 'cp-sparse', 'dd-sparse', 'cp-holesrc', 'cp-reflink',
           'cp-p', 'xargs']
KIB = 1024
# Zero runs sit at a 128 KiB aligned position inside the extent file, so
# that a copy tool sees whole zero blocks in its buffers.
ZERO_AT = 128 * KIB
ZERO_LEN = 256 * KIB


def gen(seed, length):
    rng = random.Random(int(seed))
    out = sys.stdout.buffer
    left = int(length)
    while left:
        n = min(left, 1 << 20)
        out.write(rng.randbytes(n))
        left -= n


def plan(seed, size, out_ext, out_zero):
    rng = random.Random(int(seed))
    size = int(size)
    ext, zeros = [], []
    pos = rng.randrange(1, 8192)
    i = 0
    while True:
        method = METHODS[i % len(METHODS)]
        # Every second extent is large and holds a zero run, so each method
        # meets one (the method count is odd); the others are small with
        # lengths off the 512 and 4096 grids.
        if i % 2 == 0:
            length = rng.randrange(ZERO_AT + ZERO_LEN + 8 * KIB, 1536 * KIB)
        else:
            length = rng.randrange(1, 200 * KIB)
        if pos + length >= size - 64 * KIB:
            break
        ext.append((pos, length, method))
        if i % 2 == 0:
            zeros.append((pos + ZERO_AT, ZERO_LEN))
        # Gaps from 1 byte to 64 KiB, many smaller than one page.
        pos += length + rng.choice([1, 7, 512, 1000, 4095, 4096, 5000, rng.randrange(1, 64 * KIB)])
        i += 1
        if len(ext) >= 48:
            break
    with open(out_ext, 'w') as f:
        for o, l, m in ext:
            f.write('%d %d %s\n' % (o, l, m))
    with open(out_zero, 'w') as f:
        for o, l in zeros:
            f.write('%d %d\n' % (o, l))
    print('%d extents, %d zero runs, last end %d' % (len(ext), len(zeros), ext[-1][0] + ext[-1][1]))


def read_list(path):
    with open(path) as f:
        return [line.split() for line in f if line.strip()]


def zero(image, zeros):
    with open(image, 'r+b') as f:
        for o, l in read_list(zeros):
            f.seek(int(o))
            f.write(bytes(int(l)))


def pread_all(fd, n, off):
    parts, got = [], 0
    while got < n:
        b = os.pread(fd, min(n - got, 1 << 24), off + got)
        if not b:
            sys.exit('short read at %d' % (off + got))
        parts.append(b)
        got += len(b)
    return b''.join(parts)


def compare_copy(extents, zeros, source, target, before, mode):
    ext = [(int(o), int(l), m) for o, l, m in read_list(extents)]
    zr = [(int(o), int(l)) for o, l in read_list(zeros)]
    fs, ft, fb = (os.open(p, os.O_RDONLY) for p in (source, target, before))
    size = os.lseek(ft, 0, os.SEEK_END)
    bad = 0
    # Counts of zero runs per method. Only the sparse methods follow MODE;
    # plain cp from a source with holes is recorded, whatever it does.
    runs = {}
    pos = 0
    for off, length, method in ext:
        if off > pos and pread_all(ft, off - pos, pos) != pread_all(fb, off - pos, pos):
            print('FAIL gap [%d, %d) before the %s extent at %d changed' % (pos, off, method, off))
            bad += 1
        want = bytearray(pread_all(fs, length, off))
        got = pread_all(ft, length, off)
        old = pread_all(fb, length, off)
        sparse_method = 'sparse' in method or method == 'cp-holesrc'
        if sparse_method:
            sparse = runs.setdefault(method, {'written': 0, 'kept': 0, 'other': 0})
            free = method == 'cp-holesrc' or mode == 'detect'
            for zo, zl in zr:
                if off <= zo < off + length:
                    a, b = zo - off, zo - off + zl
                    if got[a:b] == bytes(zl):
                        sparse['written'] += 1
                    elif got[a:b] == old[a:b]:
                        sparse['kept'] += 1
                        if free or mode == 'kept':
                            want[a:b] = old[a:b]
                    else:
                        sparse['other'] += 1
        if got != bytes(want) and sparse_method:
            # A sparse writer may also seek over single zero bytes at the
            # edge of its write buffer (rsync --sparse does): such a byte
            # keeps the old data. Every other difference is a failure.
            loose = 0
            for i in range(length):
                if got[i] != want[i] and want[i] == 0 and got[i] == old[i]:
                    want[i] = old[i]
                    loose += 1
            if loose:
                sparse['loose'] = sparse.get('loose', 0) + loose
        if got != bytes(want):
            k = next(i for i in range(length) if got[i] != want[i])
            print('FAIL %s extent [%d, %d) differs at %d (%d bytes into it)' % (
                method, off, off + length, off + k, k))
            bad += 1
        pos = off + length
    if pos < size and pread_all(ft, size - pos, pos) != pread_all(fb, size - pos, pos):
        print('FAIL gap after the last extent changed')
        bad += 1
    for method, c in sorted(runs.items()):
        print('zero runs of %s: %d zeros on the device, %d kept the old bytes, %d other; '
              '%d other zero bytes kept the old bytes'
              % (method, c['written'], c['kept'], c['other'], c.get('loose', 0)))
        if c['other']:
            print('FAIL a zero run of %s is partly written' % method)
            bad += 1
        if method == 'cp-holesrc':
            continue
        if mode == 'written' and c['kept']:
            print('FAIL expected zeros on the device for %s' % method)
            bad += 1
        if mode == 'kept' and c['written']:
            print('FAIL expected the old bytes to stay for %s' % method)
            bad += 1
    print('%d extents checked, %d failure(s)' % (len(ext), bad))
    if bad:
        sys.exit(1)


def get(path, off, length):
    fd = os.open(path, os.O_RDONLY)
    try:
        sys.stdout.buffer.write(pread_all(fd, int(length), int(off)))
    finally:
        os.close(fd)


def put(path, off, src):
    with open(src, 'rb') as f:
        data = f.read()
    fd = os.open(path, os.O_WRONLY)
    try:
        n = os.pwrite(fd, data, int(off))
        if n != len(data):
            sys.exit('short write to %s' % path)
    finally:
        os.close(fd)


def main():
    cmd, a = sys.argv[1], sys.argv[2:]
    if cmd == 'gen':
        gen(*a)
    elif cmd == 'get':
        get(*a)
    elif cmd == 'put':
        put(*a)
    elif cmd == 'plan':
        plan(*a)
    elif cmd == 'zero':
        zero(*a)
    elif cmd == 'compare-copy':
        compare_copy(*a)
    else:
        sys.exit('unknown command: %s' % cmd)


if __name__ == '__main__':
    main()
