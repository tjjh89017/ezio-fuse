#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Request sizes and requests in flight from a log of ezio-fuse --debug.

fuselog.py LOG: print one JSON object, with one entry for READ and WRITE.
"""
import collections
import json
import re
import sys

RX = re.compile(r'rx (\d+): (READ|WRITE) n(\d+) \{Fh \d+ \[\d+ \+(\d+)\)')
TX = re.compile(r'tx (\d+): ')


def main():
    sizes = {'READ': collections.Counter(), 'WRITE': collections.Counter()}
    pending = {}
    now, now_inode = collections.Counter(), collections.Counter()
    peak, peak_inode = collections.Counter(), collections.Counter()
    with open(sys.argv[1], errors='replace') as f:
        for line in f:
            m = RX.search(line)
            if m:
                op, inode = m.group(2), m.group(3)
                sizes[op][int(m.group(4))] += 1
                pending[m.group(1)] = (op, inode)
                now[op] += 1
                now_inode[op, inode] += 1
                peak[op] = max(peak[op], now[op])
                peak_inode[op] = max(peak_inode[op], now_inode[op, inode])
                continue
            m = TX.search(line)
            if m and m.group(1) in pending:
                op, inode = pending.pop(m.group(1))
                now[op] -= 1
                now_inode[op, inode] -= 1
    out = {}
    for op, c in sizes.items():
        if c:
            out[op] = {
                'requests': sum(c.values()), 'bytes': sum(k * v for k, v in c.items()),
                'common_sizes': dict((str(k), v) for k, v in c.most_common(5)),
                'peak_in_flight': peak[op], 'peak_in_flight_one_inode': peak_inode[op]}
    print(json.dumps(out))


if __name__ == '__main__':
    main()
