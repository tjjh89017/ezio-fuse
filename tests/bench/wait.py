#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Wait until a client has the whole torrent, and print the start and the finish.

wait.py CLIENT ENDPOINT TIMEOUT PID [TORRENT SAVE_PATH [seed]]

CLIENT is lt (ENDPOINT is the status file of client.py), ezio (gRPC address) or
qb (WebUI URL). With TORRENT it adds the torrent first. The start is the time
directly before that request, or the add of client.py for lt, or 0. It polls
every 50 ms, as client.py does; qBittorrent renews its state less often, by its
setting refresh_interval. The end of the process PID is an error.
"""
import contextlib
import functools
import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'e2e'))
import bt  # noqa: E402

# A request for the peers of qBittorrent would only add load to the client.
STATUS = {'ezio': bt.ezio_status, 'qb': functools.partial(bt.qb_status, links=False)}


def finished(client, endpoint):
    """Times of the start and of the finish, or None."""
    if client != 'lt':
        return (0, time.time()) if STATUS[client](endpoint)[0] else None
    with open(endpoint) as f:
        s = json.load(f)
    if s['error']:
        sys.exit('libtorrent error: %s' % s['error'])
    return (s['added'], s['finished']) if s['finished'] else None


def add(client, endpoint, torrent, save_path, mode=''):
    """Add the torrent and return the time directly before the request."""
    # The status request opens the connection and loads the modules.
    STATUS[client](endpoint)
    if client == 'ezio':
        return bt.ezio_add(endpoint, torrent, save_path, mode == 'seed')
    # Without "forced" the torrent is paused until a later tick of the session.
    with contextlib.redirect_stdout(sys.stderr):
        return bt.qb_add(endpoint, torrent, save_path, forced=True)


def running(pid):
    try:
        with open('/proc/%s/stat' % pid) as f:
            return f.read().rsplit(')', 1)[1].split()[0] != 'Z'
    except OSError:
        return False


def main():
    client, endpoint, timeout, pid = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4]
    # One connection for all requests.
    bt.ezio_stub = functools.lru_cache(bt.ezio_stub)
    started = add(client, endpoint, *sys.argv[5:]) if len(sys.argv) > 5 else 0
    end = time.monotonic() + timeout
    last = ''
    while time.monotonic() < end:
        try:
            t = finished(client, endpoint)
        except Exception as e:  # noqa: BLE001 - the client can be not ready yet
            t, last = None, repr(e)
        if t:
            print('%.3f %.3f' % (started or t[0], t[1]))
            return
        if not running(pid):
            sys.exit('%s: the client (pid %s) has exited; last error: %s' % (client, pid, last))
        time.sleep(0.05)
    sys.exit('timeout after %.0f s: %s %s; last error: %s' % (timeout, client, endpoint, last))


if __name__ == '__main__':
    main()
