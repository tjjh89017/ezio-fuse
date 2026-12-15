#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Resource samples of the ezio-fuse daemons of a stress job.

procwatch.py sample OUT INTERVAL
    every INTERVAL seconds, append "time pid rss_kib fds threads" for each
    process whose name starts with ezio-fuse to OUT, until killed
procwatch.py check OUT
    fail when a daemon that lived long enough grows steadily in open
    files or resident memory after its warm-up
"""
import os
import statistics
import sys
import time

# A daemon is judged after a warm-up of 60 s (Go heap, splice pipe pool and
# page cache settle), and only when it then has 20 samples or more.
WARMUP_S = 60
MIN_SAMPLES = 20
# Open files: the device, /dev/fuse and a pool of splice pipes bounded by
# the server threads. A leak of one fd per request soon passes 64.
FD_GROWTH = 64
# Memory: the Go heap with GOGC=100 can double between two collections, so
# allow 50 % and 32 MiB over the median of the first quarter.
RSS_FACTOR = 1.5
RSS_SLACK_KIB = 32 * 1024


def processes():
    for entry in os.listdir('/proc'):
        if not entry.isdigit():
            continue
        try:
            with open('/proc/%s/comm' % entry) as f:
                if not f.read().startswith('ezio-fuse'):
                    continue
            rss = threads = 0
            with open('/proc/%s/status' % entry) as f:
                for line in f:
                    if line.startswith('VmRSS:'):
                        rss = int(line.split()[1])
                    elif line.startswith('Threads:'):
                        threads = int(line.split()[1])
            fds = len(os.listdir('/proc/%s/fd' % entry))
        except OSError:
            continue
        yield int(entry), rss, fds, threads


def sample(out, interval):
    while True:
        now = time.time()
        with open(out, 'a') as f:
            for pid, rss, fds, threads in processes():
                f.write('%.1f %d %d %d %d\n' % (now, pid, rss, fds, threads))
        time.sleep(interval)


def check(out):
    series = {}
    with open(out) as f:
        for line in f:
            t, pid, rss, fds, threads = line.split()
            series.setdefault(pid, []).append((float(t), int(rss), int(fds), int(threads)))
    bad = 0
    judged = 0
    for pid, rows in sorted(series.items()):
        start = rows[0][0]
        rows = [r for r in rows if r[0] - start >= WARMUP_S]
        if len(rows) < MIN_SAMPLES:
            continue
        judged += 1
        quarter = len(rows) // 4
        first, last = rows[:quarter], rows[-quarter:]
        fd0 = statistics.median(r[2] for r in first)
        fd1 = statistics.median(r[2] for r in last)
        rss0 = statistics.median(r[1] for r in first)
        rss1 = statistics.median(r[1] for r in last)
        thr = max(r[3] for r in rows)
        print('daemon %s: %d samples over %.0f s, fds %g -> %g, rss %g -> %g KiB, threads max %d'
              % (pid, len(rows), rows[-1][0] - rows[0][0], fd0, fd1, rss0, rss1, thr))
        if fd1 > fd0 + FD_GROWTH:
            print('FAIL: daemon %s: open files grow from %g to %g' % (pid, fd0, fd1))
            bad += 1
        if rss1 > rss0 * RSS_FACTOR + RSS_SLACK_KIB:
            print('FAIL: daemon %s: resident memory grows from %g to %g KiB' % (pid, rss0, rss1))
            bad += 1
    print('resource check: %d daemon(s) judged, %d growth failure(s)' % (judged, bad))
    sys.exit(1 if bad else 0)


def main():
    if sys.argv[1] == 'sample':
        sample(sys.argv[2], float(sys.argv[3]))
    elif sys.argv[1] == 'check':
        check(sys.argv[2])
    else:
        sys.exit('unknown command %s' % sys.argv[1])


if __name__ == '__main__':
    main()
