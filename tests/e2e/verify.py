#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Compare a restored device with its source, extent by extent.

verify.py extents TORRENT [--require-subpage]
    print the name width, the extent count, the bytes of the torrent and
    the count of extents and gaps that do not fill whole 4 KiB pages;
    --require-subpage fails when one of these counts is zero
verify.py sizes TORRENT MOUNT DEVICE_SIZE
    count the files on MOUNT by size, to see if a client truncates them
verify.py compare TORRENT SOURCE TARGET BEFORE
    every extent of TORRENT is equal on SOURCE and TARGET, and every byte
    outside the extents is equal on TARGET and BEFORE (TARGET before the
    restore)

The file names of the torrent are hex byte offsets on the device.
"""
import os
import sys

CHUNK = 4 * 1024 * 1024


def bdecode(data, i=0):
    c = data[i:i + 1]
    if c == b'i':
        j = data.index(b'e', i)
        return int(data[i + 1:j]), j + 1
    if c == b'l':
        out, i = [], i + 1
        while data[i:i + 1] != b'e':
            v, i = bdecode(data, i)
            out.append(v)
        return out, i + 1
    if c == b'd':
        out, i = {}, i + 1
        while data[i:i + 1] != b'e':
            k, i = bdecode(data, i)
            v, i = bdecode(data, i)
            out[k] = v
        return out, i + 1
    j = data.index(b':', i)
    n = int(data[i:j])
    return data[j + 1:j + 1 + n], j + 1 + n


def extents(torrent):
    with open(torrent, 'rb') as f:
        meta, _ = bdecode(f.read())
    info = meta[b'info']
    if b'files' not in info:
        sys.exit('single file torrent: expected a directory of offset files')
    out, widths = [], set()
    for fe in info[b'files']:
        name = fe[b'path'][-1].decode()
        if len(fe[b'path']) != 1:
            sys.exit('nested path in torrent: %r' % fe[b'path'])
        out.append((int(name, 16), fe[b'length']))
        widths.add(len(name))
    out.sort()
    for (a, la), (b, _) in zip(out, out[1:]):
        if a + la > b:
            sys.exit('overlapping extents at 0x%x and 0x%x' % (a, b))
    return info[b'name'].decode(), out, widths


def dev_size(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        return os.lseek(fd, 0, os.SEEK_END)
    finally:
        os.close(fd)


def same_range(fa, fb, off, length, what):
    """First differing offset in [off, off+length), or None."""
    end = off + length
    while off < end:
        n = min(CHUNK, end - off)
        a = os.pread(fa, n, off)
        b = os.pread(fb, n, off)
        if len(a) != n or len(b) != n:
            sys.exit('short read at 0x%x in %s' % (off, what))
        if a != b:
            k = next(i for i in range(n) if a[i] != b[i])
            return off + k
        off += n
    return None


PAGE = 4096


def cmd_extents(torrent, require_subpage=False):
    name, ext, widths = extents(torrent)
    gaps = [b - (a + la) for (a, la), (b, _) in zip(ext, ext[1:])]
    odd_len = sum(1 for _, l in ext if l % PAGE)
    odd_end = sum(1 for o, l in ext if (o + l) % PAGE)
    small_gaps = sum(1 for g in gaps if 0 < g < PAGE)
    print('name=%s extents=%d bytes=%d widths=%s first=0x%x last_end=0x%x' % (
        name, len(ext), sum(l for _, l in ext), ','.join(map(str, sorted(widths))),
        ext[0][0], ext[-1][0] + ext[-1][1]))
    print('extents with a length not a multiple of %d: %d' % (PAGE, odd_len))
    print('extents that end inside a %d byte page: %d' % (PAGE, odd_end))
    print('gaps between extents smaller than %d bytes: %d (smallest %d)' % (
        PAGE, small_gaps, min(gaps) if gaps else -1))
    if require_subpage and (odd_len == 0 or small_gaps == 0):
        sys.exit('the source does not prove the sub-page case: need both counts above zero')


def cmd_zeros(torrent, source, target, minimum):
    """Zero bytes inside the extents, in runs of whole 4 KiB blocks, where the
    target has other data. A client that skips zero blocks fails there."""
    _, ext, _ = extents(torrent)
    total = runs = 0
    with open(source, 'rb') as fs, open(target, 'rb') as ft:
        for off, length in ext:
            a = (off + PAGE - 1) // PAGE * PAGE
            run = 0
            while a + PAGE <= off + length:
                fs.seek(a)
                ft.seek(a)
                if fs.read(PAGE) == bytes(PAGE) and ft.read(PAGE) != bytes(PAGE):
                    total += PAGE
                    run += 1
                elif run:
                    runs += 1
                    run = 0
                a += PAGE
            runs += 1 if run else 0
    print('zero blocks in the extents over non-zero target data: %d bytes in %d runs'
          % (total, runs))
    if total < int(minimum):
        sys.exit('the source has less than %s zero bytes inside its extents: '
                 'a client that skips zero blocks is not detected' % minimum)


def cmd_sizes(torrent, mount, size):
    """Each file of the torrent on a read-write MOUNT: it exists and has the
    extent length. A read-write mount lists only created files."""
    _, ext, widths = extents(torrent)
    width = max(widths)
    count = {'exact': 0, 'missing': 0, 'other': 0}
    first = None
    for off, length in ext:
        try:
            st = os.stat(os.path.join(mount, '%0*x' % (width, off))).st_size
        except FileNotFoundError:
            st = None
        key = 'exact' if st == length else 'missing' if st is None else 'other'
        count[key] += 1
        if key != 'exact' and first is None:
            first = '0x%x: size %s, want %d' % (off, st, length)
    listed = len(os.listdir(mount))
    print('sizes of the %d files on the mount: %d the extent length, %d missing, %d other; '
          'ls lists %d names' % (len(ext), count['exact'], count['missing'], count['other'],
                                 listed))
    if first:
        sys.exit('first file with a wrong size: ' + first)
    if listed != len(ext):
        sys.exit('ls lists %d names, the torrent has %d files' % (listed, len(ext)))


def bad_bytes(fa, fb, off, end, limit=1 << 16):
    """Differing bytes in [off, min(end, off+limit))."""
    n = min(end, off + limit) - off
    a, b = os.pread(fa, n, off), os.pread(fb, n, off)
    return sum(1 for x, y in zip(a, b) if x != y), n


def cmd_compare(torrent, source, target, before):
    _, ext, _ = extents(torrent)
    size = dev_size(target)
    if dev_size(before) != size:
        sys.exit('BEFORE and TARGET differ in size')
    if ext[-1][0] + ext[-1][1] > min(size, dev_size(source)):
        sys.exit('an extent ends past the device end')
    fs, ft, fb = (os.open(p, os.O_RDONLY) for p in (source, target, before))
    bad = 0
    in_ext = gap = 0
    # Ranges in device order: ('gap', start, end, index of the extent before).
    ranges = []
    pos = 0
    for i, (off, length) in enumerate(ext):
        if off > pos:
            ranges.append(('gap', pos, off, i - 1))
        ranges.append(('extent', off, off + length, i))
        pos = off + length
    if pos < size:
        ranges.append(('gap', pos, size, len(ext) - 1))
    for kind, start, end, i in ranges:
        if kind == 'gap':
            gap += end - start
            d = same_range(ft, fb, start, end - start, 'gap')
        else:
            in_ext += end - start
            d = same_range(fs, ft, start, end - start, 'extent')
        if d is None:
            continue
        bad += 1
        if bad > 20:
            continue
        nb, span = bad_bytes(fb if kind == 'gap' else fs, ft, d, end)
        where = 'page offset %d' % (d % PAGE)
        if kind == 'gap':
            prev = ('%d bytes after the end of extent %d [0x%x, 0x%x)' % (
                d - start, i, ext[i][0], ext[i][0] + ext[i][1]) if i >= 0
                else 'before the first extent')
            print('FAIL gap [0x%x, 0x%x) of %d bytes changed at 0x%x: %s, '
                  '%d bytes before the next extent, %s; %d of the next %d bytes differ' % (
                      start, end, end - start, d, prev, end - d, where, nb, span))
        else:
            print('FAIL extent %d [0x%x, 0x%x) of %d bytes differs at 0x%x: %d bytes '
                  'into it, %d before its end, %s; %d of the next %d bytes differ' % (
                      i, start, end, end - start, d, d - start, end - d, where, nb, span))
    print('compared %d extents (%d bytes) with the source and %d bytes outside '
          'with BEFORE: %d range(s) wrong' % (len(ext), in_ext, gap, bad))
    if bad:
        sys.exit('%d range(s) wrong' % bad)


if __name__ == '__main__':
    if sys.argv[1] == 'extents':
        cmd_extents(sys.argv[2], '--require-subpage' in sys.argv[3:])
    elif sys.argv[1] == 'sizes':
        cmd_sizes(*sys.argv[2:4])
    elif sys.argv[1] == 'zeros':
        cmd_zeros(*sys.argv[2:6])
    elif sys.argv[1] == 'compare':
        cmd_compare(*sys.argv[2:6])
    else:
        sys.exit('unknown command')
