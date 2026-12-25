#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Test data of the benchmark.

data.py image KIND SIZE IMAGE INFO SEED
    a sparse source image with random extents of KIND small (1 to 64 KiB) or
    large (4 to 64 MiB), and a partclone torrent.info with 16 MiB pieces
data.py put INFO SOURCE DIR
    copy each extent of SOURCE to DIR/<name>
data.py check INFO SOURCE DIR
    compare each file of DIR with SOURCE
"""
import hashlib
import os
import random
import re
import sys

PIECE = 16 << 20


def image(kind, size, img, info, seed):
    size, rng = int(size), random.Random(int(seed))
    off, ext = 1 << 20, []
    while True:
        if kind == 'small':
            n, gap = rng.randint(1, 64) * 1024, rng.randint(1, 3) * 1024
        else:
            n, gap = rng.randint(1024, 16384) * 4096, rng.randint(1, 256) * 4096
        if off + n > size - (1 << 20):
            break
        ext.append((off, n))
        off += n + gap
    hashes, buf = [], bytearray()
    with open(img, 'wb') as f:
        f.truncate(size)
        for o, n in ext:
            b = os.urandom(n)
            f.seek(o)
            f.write(b)
            buf += b
            while len(buf) >= PIECE:
                hashes.append(hashlib.sha1(buf[:PIECE]).hexdigest())
                del buf[:PIECE]
    if buf:
        hashes.append(hashlib.sha1(buf).hexdigest())
    with open(info, 'w') as f:
        for o, n in ext:
            f.write('offset: %016x\nlength: %x\n' % (o, n))
        for h in hashes:
            f.write('sha1: %s\n' % h)
    sizes = sorted(n for _, n in ext)
    print('extents %d, bytes %d, pieces %d, extent size min %d median %d max %d'
          % (len(ext), sum(sizes), len(hashes), sizes[0], sizes[len(sizes) // 2], sizes[-1]))


def files(cmd, info, src, directory):
    with open(info) as f:
        text = f.read()
    ext = list(zip(re.findall(r'^offset: (.*)$', text, re.M), re.findall(r'^length: (.*)$', text, re.M)))
    bad = 0
    with open(src, 'rb') as s:
        for name, length in ext:
            s.seek(int(name, 16))
            want = s.read(int(length, 16))
            path = os.path.join(directory, name)
            if cmd == 'put':
                with open(path, 'wb') as f:
                    f.write(want)
                continue
            with open(path, 'rb') as f:
                got = f.read()
            if got != want:
                bad += 1
                if bad <= 5:
                    print('differs: %s (size %d, expected %d)' % (name, len(got), len(want)))
    if cmd == 'check':
        print('files checked %d, bad %d' % (len(ext), bad))
        sys.exit(1 if bad else 0)


if __name__ == '__main__':
    if sys.argv[1] == 'image':
        image(*sys.argv[2:7])
    elif sys.argv[1] in ('put', 'check'):
        files(*sys.argv[1:5])
    else:
        sys.exit('unknown command: %s' % sys.argv[1])
