#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The libtorrent client of the benchmark, over TCP only.

client.py [--disk-io BACKEND] [--min-version V] [--queue-bytes N]
          TORRENT SAVE_PATH PORT STATUS_FILE

It writes its status every 50 ms, with the time of the add and of the finish.
The add includes the parse of the torrent, because EZIO and qBittorrent also
parse it in their add request. SIGTERM stops it. --queue-bytes sets
max_queued_disk_bytes; without it the library default stays.
"""
import argparse
import json
import os
import platform
import signal
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'e2e'))
import bt  # noqa: E402

# Settings that matter for the speed, read back from the session.
REPORTED = ('aio_threads', 'hashing_threads', 'disk_write_mode', 'disk_io_write_mode',
            'disk_io_read_mode', 'max_queued_disk_bytes', 'send_buffer_watermark',
            'connections_limit', 'file_pool_size', 'checking_mem_usage',
            'enable_outgoing_tcp', 'enable_outgoing_utp')

# The plugins of a session from session_params, which lt_session makes only
# for a selected disk I/O; the other session has none. No binding lists them.
DEFAULT_PLUGINS = ['ut_pex (off by the torrent flag disable_pex)', 'ut_metadata', 'smart_ban']


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--disk-io', default='')
    parser.add_argument('--min-version', default='')
    parser.add_argument('--queue-bytes', type=int)
    parser.add_argument('torrent')
    parser.add_argument('save_path')
    parser.add_argument('port', type=int)
    parser.add_argument('status')
    a = parser.parse_args()

    import libtorrent as lt
    bt.lt_check(lt, a.disk_io, a.min_version)
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    c = lt.alert_category
    settings = bt.lt_settings(a.port)
    settings.update({
        'alert_mask': c.error | c.status | c.storage | c.tracker,
        'user_agent': 'ezio-fuse-bench',
        'enable_outgoing_tcp': True, 'enable_incoming_tcp': True,
        'enable_outgoing_utp': False, 'enable_incoming_utp': False,
    })
    if a.queue_bytes is not None:
        settings['max_queued_disk_bytes'] = a.queue_bytes
    ses = bt.lt_session(lt, settings, a.disk_io)
    got = ses.get_settings()
    if a.queue_bytes is not None and got['max_queued_disk_bytes'] != a.queue_bytes:
        sys.exit('max_queued_disk_bytes is %s, not %d' % (got['max_queued_disk_bytes'], a.queue_bytes))
    effective = {k: got[k] for k in REPORTED if k in got}
    effective['disk_io'] = a.disk_io or bt.lt_default_disk_io(bt.version_tuple(lt.__version__))
    print('libtorrent %s settings: %s' % (lt.__version__, json.dumps(effective)), flush=True)

    st = {'version': lt.__version__, 'settings': effective,
          'plugins': DEFAULT_PLUGINS if a.disk_io else [],
          'environment': {'os': platform.freedesktop_os_release()['PRETTY_NAME'],
                          'python': platform.python_version()},
          'finished': None, 'seeding': False, 'error': '',
          'cpu_at_add_s': time.process_time(), 'added': time.time()}
    atp = bt.lt_params(lt, a.torrent, a.save_path, a.disk_io)
    # By default a torrent starts paused until the session looks at its queue,
    # 0.5 s later. EZIO starts it at once, and so does wait.py for qBittorrent.
    atp.flags ^= atp.flags & (lt.torrent_flags.paused | lt.torrent_flags.auto_managed)
    st['parse_s'] = time.time() - st['added']
    h = bt.lt_add(lt, ses, atp, a.disk_io)
    while not stop:
        for alert in ses.pop_alerts():
            print('%.3f alert %s: %s' % (time.time(), type(alert).__name__, alert.message()), flush=True)
        s = h.status()
        if s.is_seeding and st['finished'] is None:
            st['finished'] = time.time()
        st.update(seeding=bool(s.is_seeding), progress=s.progress, state=str(s.state),
                  error=s.errc.message() if s.errc.value() else '', time=time.time())
        with open(a.status + '.tmp', 'w') as f:
            json.dump(st, f)
        os.replace(a.status + '.tmp', a.status)
        time.sleep(0.05)
    # The library writes its queue before the torrent is removed.
    ses.remove_torrent(h)
    end = time.monotonic() + 30
    removed = False
    while not removed and time.monotonic() < end:
        ses.wait_for_alert(500)
        removed = any(isinstance(x, lt.torrent_removed_alert) for x in ses.pop_alerts())
    del ses
    print('session closed', flush=True)


if __name__ == '__main__':
    main()
