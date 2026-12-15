#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Random file operations on a read-write ezio-fuse mount, checked against a
model in memory.

stressfs.py run MNT IMAGE SERVED OFFSET SEED SECONDS WORKERS
stressfs.py diff IMAGE DEVICE SERVED OFFSET SEED WORKERS
    the ranges where DEVICE differs from IMAGE, with the file of each
    MNT     read-write mount
    IMAGE   expected device content; it holds the device content at the
            start, and the result is written back into it at the end
    SERVED  served size (device size - OFFSET)
    OFFSET  --offset of the daemon
    WORKERS processes that run at the same time, each on its own extents

The extents do not overlap. Their offsets are aligned to 1, 512, 1024 or
4096 bytes. Each worker creates, truncates, writes, reads, maps, syncs,
unlinks and reopens files in a random order. Every read is a full read up to
the size from stat, so a short reply of the daemon fails. The main process
drops the page cache at random times.

A byte that was not written in this life of the file (since its create),
or that a truncate cut off and a later truncate or write made visible
again, holds the old device data. The kernel page cache may show it as 0,
because it zeroes the tail of a page beyond the end of the file; a read
may give either the device byte or 0 there, and nothing else. Every
written byte must read exactly. STRESS_DEVICE names the device, so that a
failure shows the device bytes too.
"""
import collections
import errno
import mmap
import os
import random
import signal
import sys
import time

KIB = 1024
ALIGNS = [1, 512, 1024, 4096]
OPS = ['create', 'truncate', 'pwrite', 'pwrite', 'pwrite', 'read', 'read', 'read',
       'pread', 'mmap', 'fsync', 'unlink', 'reopen', 'stat']


class Failure(Exception):
    pass


def plan(rng, served, count):
    extents = []
    pos = rng.randrange(0, 64 * KIB)
    while len(extents) < count:
        align = rng.choice(ALIGNS)
        pos = (pos + align - 1) // align * align
        if rng.random() < 0.5:
            length = rng.randrange(1, 64 * KIB)
        else:
            length = rng.randrange(64 * KIB, 3 * 1024 * KIB)
        if pos + length > served:
            break
        extents.append((pos, length, align))
        pos += length + rng.choice([0, 1, 7, 511, 4095, rng.randrange(1, 64 * KIB)])
    return extents


class Extent:
    def __init__(self, mnt, off, length, model):
        self.mnt = mnt
        self.off = off
        self.length = length
        self.model = model
        self.exists = False
        self.size = 0
        self.fd = None
        # 1 for each byte written in this life and not cut off since.
        self.written = bytearray(length)
        # The last operations, printed with a failure.
        self.history = collections.deque(maxlen=12)

    def path(self, rng):
        # Each spelling of the same value is the same file.
        return os.path.join(self.mnt, '0' * rng.choice([0, 0, 1, 5]) + '%x' % self.off)

    def where(self):
        return 'file %x (length %d)' % (self.off, self.length)


def pread_all(fd, size, rng):
    out = bytearray()
    while True:
        chunk = os.pread(fd, rng.choice([4096, 65536, 131072 + 17, 1 << 20]), len(out))
        if not chunk:
            return bytes(out)
        out += chunk
        if len(out) > size:
            return bytes(out)


class Worker:
    def __init__(self, number, extents, rng):
        self.number = number
        self.extents = extents
        self.rng = rng
        self.ops = 0
        self.bytes = 0
        self.zeros = 0
        self.device = os.environ.get('STRESS_DEVICE')
        self.offset = 0

    def fail(self, extent, what):
        raise Failure('worker %d, operation %d, %s: %s\n  last operations: %s'
                      % (self.number, self.ops, extent.where(), what, '; '.join(extent.history)))

    def open(self, e, flags=os.O_RDWR):
        if e.fd is None:
            e.fd = os.open(e.path(self.rng), flags)
        return e.fd

    def close(self, e):
        if e.fd is not None:
            os.close(e.fd)
            e.fd = None

    def check_size(self, e):
        size = os.stat(e.path(self.rng)).st_size
        if size != e.size:
            self.fail(e, 'size from stat is %d, model %d' % (size, e.size))

    def verify(self, e, start, data, what):
        expect = e.model[start:start + len(data)]
        if data == expect:
            return
        for i in range(len(data)):
            if data[i] == expect[i]:
                continue
            if data[i] == 0 and not e.written[start + i]:
                self.zeros += 1
                continue
            at = start + i
            device = '?'
            if self.device:
                with open(self.device, 'rb') as dev:
                    device = os.pread(dev.fileno(), 16, self.offset + e.off + at).hex()
            self.fail(e, '%s: byte %d (device offset %d) differs, %s in this life of the file; '
                      'expected %s, read %s, device %s'
                      % (what, at, self.offset + e.off + at,
                         'written' if e.written[at] else 'not written', bytes(e.model[at:at + 16]).hex(),
                         bytes(data[i:i + 16]).hex(), device))

    def check_read(self, e):
        fd = os.open(e.path(self.rng), os.O_RDONLY)
        try:
            data = pread_all(fd, e.size, self.rng)
        finally:
            os.close(fd)
        self.bytes += len(data)
        if len(data) != e.size:
            self.fail(e, 'full read gives %d bytes, size %d (short read)' % (len(data), e.size))
        self.verify(e, 0, data, 'full read')
        self.check_size(e)

    def step(self, op, e):
        rng = self.rng
        self.detail = ''
        if not e.exists and op not in ('create', 'stat'):
            op = 'create'
            self.detail = ' (instead)'
        if op == 'create':
            fd = os.open(e.path(rng), os.O_RDWR | os.O_CREAT, 0o644)
            self.close(e)
            e.fd = fd
            if not e.exists:
                e.exists, e.size = True, 0
                e.written = bytearray(e.length)
            self.check_size(e)
        elif op == 'truncate':
            size = rng.randrange(0, e.length + 1)
            if rng.random() < 0.5:
                os.ftruncate(self.open(e), size)
            else:
                os.truncate(e.path(rng), size)
            e.size = size
            e.written[size:] = bytes(e.length - size)
            self.check_size(e)
        elif op == 'pwrite':
            off = rng.randrange(0, e.length)
            n = rng.randrange(1, min(256 * KIB, e.length - off) + 1)
            data = rng.randbytes(n)
            fd = self.open(e)
            done = 0
            while done < n:
                done += os.pwrite(fd, data[done:], off + done)
            e.model[off:off + n] = data
            e.written[off:off + n] = b'\x01' * n
            e.size = max(e.size, off + n)
            self.bytes += n
            self.detail = ' [%d,%d)' % (off, off + n)
        elif op == 'read':
            self.check_read(e)
        elif op == 'pread':
            if e.size:
                off = rng.randrange(0, e.size)
                n = rng.randrange(1, e.size - off + 1)
                fd = self.open(e)
                got = os.pread(fd, n, off)
                # One pread may stop early only at the end of the file.
                while len(got) < n:
                    more = os.pread(fd, n - len(got), off + len(got))
                    if not more:
                        self.fail(e, 'pread of %d at %d stops at %d bytes, size %d' % (n, off, len(got), e.size))
                    got += more
                self.verify(e, off, got, 'pread of %d at %d' % (n, off))
                self.bytes += n
        elif op == 'mmap':
            if e.size:
                fd = self.open(e)
                with mmap.mmap(fd, e.size, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE) as m:
                    off = rng.randrange(0, e.size)
                    n = rng.randrange(1, min(64 * KIB, e.size - off) + 1)
                    if rng.random() < 0.5:
                        data = rng.randbytes(n)
                        m[off:off + n] = data
                        m.flush()
                        e.model[off:off + n] = data
                        e.written[off:off + n] = b'\x01' * n
                        self.detail = ' write [%d,%d)' % (off, off + n)
                    else:
                        self.verify(e, off, m[off:off + n], 'mapped read of %d at %d' % (n, off))
                self.bytes += n
        elif op == 'fsync':
            os.fsync(self.open(e))
        elif op == 'unlink':
            self.close(e)
            os.unlink(e.path(rng))
            e.exists = False
            try:
                os.stat(e.path(rng))
                self.fail(e, 'stat after unlink succeeds')
            except FileNotFoundError:
                pass
        elif op == 'reopen':
            self.close(e)
            self.open(e)
        elif op == 'stat':
            if e.exists:
                self.check_size(e)
            else:
                try:
                    os.stat(e.path(rng))
                    self.fail(e, 'an unlinked or uncreated name exists')
                except FileNotFoundError:
                    pass

    def run(self, deadline):
        while time.time() < deadline:
            e = self.rng.choice(self.extents)
            op = self.rng.choice(OPS)
            self.ops += 1
            before = e.size
            try:
                self.step(op, e)
                e.history.append('%s %d->%d%s' % (op, before, e.size, self.detail))
            except OSError as err:
                self.fail(e, '%s: %s' % (op, errno.errorcode.get(err.errno, err)))
        for e in self.extents:
            if e.exists:
                self.check_read(e)
            self.close(e)


def run(mnt, image, served, offset, seed, seconds, workers):
    rng = random.Random(seed)
    extents = plan(rng, served, workers * 6)
    deadline = time.time() + seconds
    children = {}
    results = os.pipe()
    with open(image, 'r+b') as img:
        for number in range(workers):
            own = [Extent(mnt, o, n, bytearray(os.pread(img.fileno(), n, offset + o)))
                   for i, (o, n, _) in enumerate(extents) if i % workers == number]
            pid = os.fork()
            if pid == 0:
                os.close(results[0])
                worker = Worker(number, own, random.Random(seed * 1000 + number))
                worker.offset = offset
                code = 0
                try:
                    worker.run(deadline)
                    # The model is the expected device content of the extents.
                    for e in own:
                        os.pwrite(img.fileno(), bytes(e.model), offset + e.off)
                    history = os.environ.get('STRESS_HISTORY')
                    if history:
                        with open(history, 'a') as f:
                            for e in own:
                                f.write('%s: %s\n' % (e.where(), '; '.join(e.history)))
                except Failure as failure:
                    print('FAIL: %s' % failure, flush=True)
                    code = 1
                os.write(results[1], b'%d %d %d\n' % (worker.ops, worker.bytes, worker.zeros))
                os._exit(code)
            children[pid] = number
    os.close(results[1])
    print('%d extents in %d workers, alignments %s, %d s'
          % (len(extents), workers, sorted({a for _, _, a in extents}), seconds), flush=True)
    failed = False
    drops = 0
    while children:
        pid, status = os.waitpid(-1, os.WNOHANG)
        if pid == 0:
            time.sleep(rng.uniform(0.2, 3))
            if os.geteuid() == 0 and rng.random() < 0.5:
                with open('/proc/sys/vm/drop_caches', 'w') as f:
                    f.write('3\n')
                drops += 1
            continue
        del children[pid]
        if os.waitstatus_to_exitcode(status) != 0 and not failed:
            failed = True
            for other in children:
                os.kill(other, signal.SIGKILL)
    ops = data = zeros = 0
    with os.fdopen(results[0]) as f:
        for line in f:
            o, b, z = line.split()
            ops += int(o)
            data += int(b)
            zeros += int(z)
    print('ops %d bytes %d cache drops %d, unwritten bytes read as 0: %d' % (ops, data, drops, zeros),
          flush=True)
    sys.exit(1 if failed else 0)


def diff(image, device, served, offset, seed, workers):
    extents = plan(random.Random(seed), served, workers * 6)
    with open(image, 'rb') as f:
        want = f.read()
    with open(device, 'rb') as f:
        got = f.read(len(want))
    ranges = []
    i = 0
    while i < len(want) and len(ranges) < 20:
        if want[i] == got[i]:
            i += 1
            continue
        start = i
        while i < len(want) and want[i] != got[i]:
            i += 1
        ranges.append((start, i))
    for start, end in ranges:
        where = 'outside every file'
        for o, n, _ in extents:
            if offset + o <= start < offset + o + n:
                where = 'file %x (length %d) at %d to %d' % (o, n, start - offset - o, end - offset - o)
        zeros = got[start:end].count(0)
        print('device bytes %d to %d differ (%d bytes, %d of them 0), %s; expected %s, device %s'
              % (start, end, end - start, zeros, where, want[start:start + 16].hex(), got[start:start + 16].hex()))


def main():
    if sys.argv[1] == 'run':
        mnt, image = sys.argv[2], sys.argv[3]
        served, offset, seed, seconds, workers = (int(v) for v in sys.argv[4:9])
        run(mnt, image, served, offset, seed, seconds, workers)
    elif sys.argv[1] == 'diff':
        image, device = sys.argv[2], sys.argv[3]
        served, offset, seed, workers = (int(v) for v in sys.argv[4:8])
        diff(image, device, served, offset, seed, workers)
    else:
        sys.exit('unknown command %s' % sys.argv[1])


if __name__ == '__main__':
    main()
