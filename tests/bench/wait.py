#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Wait until a client has the whole torrent, and print the time of the finish.

wait.py CLIENT ENDPOINT TIMEOUT PID

It polls every 0.1 s. CLIENT is lt (ENDPOINT is the status file of client.py),
ezio (gRPC address) or qb (WebUI URL). The end of the process PID is an error.
"""
import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'e2e'))
import bt  # noqa: E402


def finished(client, endpoint):
    """Time of the finish, or None."""
    if client != 'lt':
        return time.time() if bt.STATUS[client](endpoint)[0] else None
    with open(endpoint) as f:
        s = json.load(f)
    if s['error']:
        sys.exit('libtorrent error: %s' % s['error'])
    return s['finished']


def running(pid):
    try:
        with open('/proc/%s/stat' % pid) as f:
            return f.read().rsplit(')', 1)[1].split()[0] != 'Z'
    except OSError:
        return False


def main():
    client, endpoint, timeout, pid = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4]
    end = time.monotonic() + timeout
    last = ''
    while time.monotonic() < end:
        try:
            t = finished(client, endpoint)
        except Exception as e:  # noqa: BLE001 - the client can be not ready yet
            t, last = None, repr(e)
        if t:
            print('%.3f' % t)
            return
        if not running(pid):
            sys.exit('%s: the client (pid %s) has exited; last error: %s' % (client, pid, last))
        time.sleep(0.1)
    sys.exit('timeout after %.0f s: %s %s; last error: %s' % (timeout, client, endpoint, last))


if __name__ == '__main__':
    main()
