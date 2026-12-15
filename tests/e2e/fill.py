#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Fill a mounted file system with random files of mixed sizes.

fill.py DIR FIRST_MIB SECOND_MIB SMALL_FILES [SEED]

It writes about FIRST_MIB, deletes about 40 % of the files, syncs, then
writes about SECOND_MIB more. The new files reuse the freed blocks, so
the used blocks are fragmented and the partclone extents are many.
Last it writes SMALL_FILES files of one to three file system blocks and
deletes every second one. With 1 KiB blocks this gives extents whose
length is not a multiple of 4 KiB and gaps smaller than 4 KiB.
"""
import os
import random
import sys

MIB = 1024 * 1024


def write_files(rng, root, budget, prefix):
    names = []
    total = 0
    i = 0
    while total < budget:
        # Log-uniform from 1 KiB to 24 MiB, with some odd sizes.
        size = int(2 ** rng.uniform(10, 24.6)) + rng.randrange(0, 4096)
        size = min(size, budget - total + 1024)
        sub = os.path.join(root, '%s%02d' % (prefix, i % 7))
        os.makedirs(sub, exist_ok=True)
        path = os.path.join(sub, 'f%04d.bin' % i)
        with open(path, 'wb') as f:
            left = size
            while left:
                n = min(left, 4 * MIB)
                f.write(rng.randbytes(n))
                left -= n
        names.append(path)
        total += size
        i += 1
    return names, total


def small_files(rng, root, count):
    bs = os.statvfs(root).f_bsize
    sub = os.path.join(root, 'small')
    os.makedirs(sub, exist_ok=True)
    names = []
    for i in range(count):
        # 1 to 3 blocks; the last block is partly used.
        size = rng.randrange(1, 3 * bs)
        path = os.path.join(sub, 's%05d.bin' % i)
        with open(path, 'wb') as f:
            f.write(rng.randbytes(size))
            # fsync per file: the allocator then places the files one after
            # the other in creation order.
            os.fsync(f.fileno())
        names.append(path)
    os.sync()
    for p in names[1::2]:
        os.unlink(p)
    os.sync()
    print('small: block size %d, %d files, deleted %d' % (bs, count, len(names[1::2])))


def main():
    root, first, second = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    count = int(sys.argv[4])
    seed = int(sys.argv[5]) if len(sys.argv) > 5 else random.randrange(1 << 30)
    print('seed %d' % seed)
    rng = random.Random(seed)
    names, total = write_files(rng, root, first * MIB, 'a')
    os.sync()
    gone = rng.sample(names, len(names) * 2 // 5)
    for p in gone:
        os.unlink(p)
    os.sync()
    print('phase 1: %d files, %d bytes; deleted %d files' % (len(names), total, len(gone)))
    names2, total2 = write_files(rng, root, second * MIB, 'b')
    os.sync()
    print('phase 2: %d files, %d bytes' % (len(names2), total2))
    small_files(rng, root, count)


if __name__ == '__main__':
    main()
