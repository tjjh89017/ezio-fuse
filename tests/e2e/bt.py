#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Drive the BitTorrent clients of the end-to-end tests.

bt.py lt-run TORRENT SAVE_PATH PORT STATUS_FILE [WRITE_MODE [PROTOCOL
        [DISK_IO [MIN_VERSION]]]]
    a libtorrent session in the foreground; it writes its status to
    STATUS_FILE every second and leaves cleanly on SIGTERM; PROTOCOL is
    tcp (default) or utp, and the peers use only that one; DISK_IO is pread,
    mmap or posix and needs libtorrent 2.1; a libtorrent older than
    MIN_VERSION is an error
bt.py tr-add RPC_URL TORRENT SAVE_PATH [verify]
    add to transmission-daemon; "verify" checks the local data first
bt.py qb-add WEBUI_URL TORRENT SAVE_PATH
    add to qbittorrent-nox
bt.py ezio-add ADDR TORRENT SAVE_PATH [seed]
bt.py ezio-shutdown ADDR
    EZIO over gRPC; needs the ezio_pb2 modules on PYTHONPATH
bt.py wait CLIENT ENDPOINT TIMEOUT LABEL
    wait until the torrent is complete: CLIENT is lt (ENDPOINT is the
    status file), tr (RPC URL), qb (WebUI URL), a2 (aria2 JSON-RPC URL)
    or ezio (gRPC address)
bt.py ping CLIENT ENDPOINT
    exit 0 when the RPC of tr, qb, a2 or ezio answers
bt.py qb-info WEBUI_URL
    print the qBittorrent and libtorrent versions and the disk I/O type
bt.py info-hash TORRENT
bt.py check-torrent TORRENT TRACKER_URL
    the torrent names TRACKER_URL as its only tracker
bt.py netwatch OUT PID...
    sample `ss -tunap` every 0.5 s until SIGTERM; write each socket of the
    PIDs with a peer address outside loopback to OUT; print the sample count
"""
import base64
import json
import os
import signal
import sys
import time
import urllib.parse
import urllib.request
import uuid


# --- libtorrent ------------------------------------------------------------

def alert_mask(lt):
    if hasattr(lt, 'alert_category'):
        c = lt.alert_category
        return c.error | c.status | c.storage | c.tracker | c.connect
    c = lt.alert.category_t
    return (c.error_notification | c.status_notification | c.storage_notification
            | c.tracker_notification)


# disk_write_mode of libtorrent 2.0.10 and later.
LT_WRITE_MODES = {'always_pwrite': 0, 'always_mmap_write': 1, 'auto_mmap_write': 2}


# Peer protocols of libtorrent: (TCP, uTP). Two libtorrent clients over uTP
# can stall for 60 s (request_timeout) when the leecher writes more slowly
# than data arrives, so the tests use TCP and test uTP as a variant.
LT_PROTOCOLS = {'tcp': (True, False), 'utp': (False, True)}

# peer_info flag of a uTP connection; the bindings do not export it.
LT_UTP_SOCKET = 1 << 17


# Address of the swarm on a dummy interface; see transfer.sh.
SWARM_IP = os.environ.get('SWARM_IP', '127.0.0.1')


# Disk I/O backends that the bindings of libtorrent 2.1 can select.
LT_DISK_IO = ('pread', 'mmap', 'posix')


def version_tuple(text):
    return tuple(int(n) for n in text.split('.')[:3])


def lt_default_disk_io(version):
    if version >= (2, 1):
        return 'pread (2.1 default)'
    # 2.0 writes with pwrite or through the map by disk_write_mode.
    return 'mmap storage (2.0 default)' if version >= (2, 0) else 'pread/pwrite (1.x)'


def lt_check(lt, disk_io='', min_version=''):
    """End the program when the library is too old or has no backend DISK_IO."""
    if min_version and version_tuple(lt.__version__) < version_tuple(min_version):
        sys.exit('libtorrent %s is older than %s' % (lt.__version__, min_version))
    # The library takes an unknown name as the default without an error, and
    # its getter never shows the selection, so check the request here.
    if disk_io and disk_io not in LT_DISK_IO:
        sys.exit('unknown disk I/O backend: %s' % disk_io)
    if disk_io and not hasattr(lt.session_params, 'disk_io_constructor'):
        sys.exit('libtorrent %s cannot select a disk I/O backend' % lt.__version__)


def lt_settings(port):
    """Settings of every session: one address, no discovery of peers."""
    return {
        'listen_interfaces': '%s:%d' % (SWARM_IP, int(port)),
        'outgoing_interfaces': SWARM_IP,
        'enable_dht': False,
        'enable_lsd': False,
        'enable_upnp': False,
        'enable_natpmp': False,
        # Seeder and leecher share 127.0.0.1.
        'allow_multiple_connections_per_ip': True,
    }


def lt_session(lt, settings, disk_io):
    if not disk_io:
        # flags 0: no default plugins, so no ut_pex (PEX) and no ut_metadata.
        try:
            ses = lt.session(settings, 0)
        except TypeError as e:
            sys.exit('libtorrent session(settings, flags) is missing, PEX stays on: %s' % e)
        print('session without default plugins: PEX off', flush=True)
        return ses
    # A session from session_params has the default plugins; the torrent
    # flag disable_pex keeps PEX off.
    params = lt.session_params()
    params.settings = settings
    params.disk_io_constructor = disk_io + '_disk_io_constructor'
    return lt.session(params)


def lt_params(lt, torrent, save_path, disk_io):
    atp = lt.add_torrent_params()
    atp.ti = lt.torrent_info(torrent)
    atp.save_path = save_path
    if disk_io:
        atp.flags |= lt.torrent_flags.disable_pex
    return atp


def lt_add(lt, ses, atp, disk_io):
    h = ses.add_torrent(atp)
    if disk_io:
        if not h.flags() & lt.torrent_flags.disable_pex:
            sys.exit('libtorrent did not take disable_pex')
        print('torrent with disable_pex: PEX off', flush=True)
    return h


def lt_run(torrent, save_path, port, status_file, write_mode='', protocol='tcp',
           disk_io='', min_version=''):
    import libtorrent as lt
    version = version_tuple(lt.__version__)
    lt_check(lt, disk_io, min_version)
    print('libtorrent %s, disk I/O: %s' % (
        lt.__version__, disk_io + ' (requested)' if disk_io else lt_default_disk_io(version)),
        flush=True)
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    signal.signal(signal.SIGINT, lambda *_: stop.append(1))
    settings = lt_settings(port)
    settings.update({'alert_mask': alert_mask(lt), 'user_agent': 'ezio-fuse-e2e'})
    if write_mode:
        settings['disk_write_mode'] = LT_WRITE_MODES[write_mode]
    tcp, utp = LT_PROTOCOLS[protocol or 'tcp']
    settings.update({'enable_outgoing_tcp': tcp, 'enable_incoming_tcp': tcp,
                     'enable_outgoing_utp': utp, 'enable_incoming_utp': utp})
    ses = lt_session(lt, settings, disk_io)
    got = ses.get_settings()
    print('disk_write_mode: %s' % got.get('disk_write_mode', 'not supported'), flush=True)
    print('peer protocol: tcp %s, utp %s' % (got['enable_outgoing_tcp'],
                                             got['enable_outgoing_utp']), flush=True)
    h = lt_add(lt, ses, lt_params(lt, torrent, save_path, disk_io), disk_io)
    last = 0.0
    while not stop:
        for a in ses.pop_alerts():
            print('alert %s: %s' % (type(a).__name__, a.message()), flush=True)
        now = time.monotonic()
        if now - last >= 1:
            last = now
            s = h.status()
            links = {'tcp': 0, 'utp': 0}
            for p in h.get_peer_info():
                links['utp' if p.flags & LT_UTP_SOCKET else 'tcp'] += 1
            st = {
                'progress': s.progress,
                'state': str(s.state),
                'finished': bool(s.is_finished),
                'seeding': bool(s.is_seeding),
                'peers': s.num_peers,
                'links': links,
                'done': s.total_done,
                'wanted': s.total_wanted,
                'error': s.errc.message() if s.errc.value() else '',
                'time': time.time(),
            }
            tmp = status_file + '.tmp'
            with open(tmp, 'w') as f:
                json.dump(st, f)
            os.replace(tmp, status_file)
        time.sleep(0.2)
    print('stop: remove the torrent and close the session', flush=True)
    ses.remove_torrent(h)
    end = time.monotonic() + 30
    removed = False
    while not removed and time.monotonic() < end:
        ses.wait_for_alert(500)
        for a in ses.pop_alerts():
            print('alert %s: %s' % (type(a).__name__, a.message()), flush=True)
            removed = removed or isinstance(a, lt.torrent_removed_alert)
    ses.pause()
    del ses
    print('session closed', flush=True)


# --- HTTP helpers ----------------------------------------------------------

def http(url, data=None, headers=None, timeout=30):
    req = urllib.request.Request(url, data=data, headers=headers or {})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


# --- Transmission ----------------------------------------------------------

_TR_SESSION = {}


def tr_rpc(url, method, **args):
    body = json.dumps({'method': method, 'arguments': args}).encode()
    for _ in range(2):
        hdr = {'Content-Type': 'application/json'}
        if url in _TR_SESSION:
            hdr['X-Transmission-Session-Id'] = _TR_SESSION[url]
        try:
            out = json.loads(http(url, body, hdr))
        except urllib.error.HTTPError as e:
            # 409 hands out the session id for the next request.
            if e.code == 409:
                _TR_SESSION[url] = e.headers['X-Transmission-Session-Id']
                continue
            raise
        if out.get('result') != 'success':
            raise RuntimeError('transmission %s: %s' % (method, out.get('result')))
        return out.get('arguments', {})
    raise RuntimeError('transmission: no session id')


def tr_add(url, torrent, save_path, verify=False):
    with open(torrent, 'rb') as f:
        meta = base64.b64encode(f.read()).decode()
    r = tr_rpc(url, 'torrent-add', metainfo=meta, **{'download-dir': save_path,
                                                      'paused': verify})
    t = r.get('torrent-added') or r.get('torrent-duplicate')
    print('transmission added id %s' % t['id'])
    if verify:
        tr_rpc(url, 'torrent-verify', ids=[t['id']])
        tr_rpc(url, 'torrent-start', ids=[t['id']])


TR_FIELDS = ['id', 'percentDone', 'status', 'error', 'errorString',
             'leftUntilDone', 'peersConnected', 'haveValid', 'recheckProgress']


# A stop must last this many consecutive samples and seconds to fail.
TR_STOP_SAMPLES = 5
TR_STOP_SECONDS = 4.0
# RPC URL -> (consecutive stopped samples, monotonic time of the first one).
_TR_STOPPED = {}


def tr_status(url):
    ts = tr_rpc(url, 'torrent-get', fields=TR_FIELDS)['torrents']
    if len(ts) != 1:
        _TR_STOPPED.pop(url, None)
        return None, 'torrents: %d' % len(ts), str(ts)
    t = ts[0]
    # error 3 is a local error such as an I/O error; 1 and 2 are tracker ones.
    if t['error'] == 3:
        raise RuntimeError('transmission local error: %s' % t['errorString'])
    # status 0: stopped. With torrent-added-verify-mode full, Transmission
    # shows a stop for a moment before the verify is queued and between the
    # verify and the start. Nothing in the test stops a torrent, so only a
    # stop that lasts is an error.
    if t['status'] == 0 and t['recheckProgress'] == 0:
        count, first = _TR_STOPPED.get(url, (0, time.monotonic()))
        count += 1
        _TR_STOPPED[url] = (count, first)
        lasted = time.monotonic() - first
        if count >= TR_STOP_SAMPLES and lasted >= TR_STOP_SECONDS:
            raise RuntimeError('transmission stopped the torrent for %d samples (%.1f s): '
                               'error %s %r: %s' % (count, lasted, t['error'],
                                                    t['errorString'], json.dumps(t)))
        return False, t['percentDone'], 'stopped (%d of %d samples): %s' % (
            count, TR_STOP_SAMPLES, json.dumps(t))
    _TR_STOPPED.pop(url, None)
    # status 5 and 6: queued to seed and seeding; 1 and 2: verify.
    done = t['percentDone'] >= 1 and t['leftUntilDone'] == 0 and t['status'] in (5, 6)
    return done, t['percentDone'], json.dumps(t)


# --- aria2 -------------------------------------------------------------------

def a2_rpc(url, method, *params):
    body = json.dumps({'jsonrpc': '2.0', 'id': 'e2e', 'method': method,
                       'params': list(params)}).encode()
    out = json.loads(http(url, body, {'Content-Type': 'application/json'}))
    if 'error' in out:
        raise RuntimeError('aria2 %s: %s' % (method, out['error']))
    return out['result']


A2_KEYS = ['gid', 'status', 'completedLength', 'totalLength', 'verifiedLength',
           'seeder', 'numSeeders', 'connections', 'errorCode', 'errorMessage', 'dir']


def a2_status(url):
    for t in a2_rpc(url, 'aria2.tellStopped', 0, 10, A2_KEYS):
        if t['status'] == 'error':
            raise RuntimeError('aria2 error %s: %s' % (t.get('errorCode'), t.get('errorMessage')))
    act = a2_rpc(url, 'aria2.tellActive', A2_KEYS)
    if len(act) != 1:
        return None, 'downloads: %d' % len(act), ''
    t = act[0]
    total = int(t['totalLength'])
    done = total > 0 and int(t['completedLength']) == total and t.get('seeder') == 'true'
    return done, int(t['completedLength']) / max(total, 1), json.dumps(t)


# --- qBittorrent -----------------------------------------------------------

def qb_add(url, torrent, save_path, forced=False):
    boundary = uuid.uuid4().hex
    fields = {'savepath': save_path, 'autoTMM': 'false', 'contentLayout': 'Original',
              'skip_checking': 'false', 'paused': 'false', 'stopped': 'false',
              'root_folder': 'true'}
    if forced:
        fields['forced'] = 'true'
    parts = []
    for k, v in fields.items():
        parts.append(('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                      % (boundary, k, v)).encode())
    with open(torrent, 'rb') as f:
        data = f.read()
    parts.append(('--%s\r\nContent-Disposition: form-data; name="torrents"; '
                  'filename="%s"\r\nContent-Type: application/x-bittorrent\r\n\r\n'
                  % (boundary, os.path.basename(torrent))).encode() + data + b'\r\n')
    parts.append(('--%s--\r\n' % boundary).encode())
    started = time.time()
    out = http(url + '/api/v2/torrents/add', b''.join(parts),
               {'Content-Type': 'multipart/form-data; boundary=%s' % boundary})
    print('qbittorrent add: %s' % out.decode(errors='replace'))
    if out.strip() not in (b'Ok.', b''):
        raise RuntimeError('qbittorrent refused the torrent')
    return started


QB_DONE = ('uploading', 'stalledUP', 'queuedUP', 'forcedUP', 'pausedUP', 'stoppedUP')


def qb_status(url, links=True):
    ts = json.loads(http(url + '/api/v2/torrents/info'))
    if len(ts) != 1:
        return None, 'torrents: %d' % len(ts), ''
    t = ts[0]
    if t['state'] in ('error', 'missingFiles'):
        raise RuntimeError('qbittorrent state %s' % t['state'])
    keys = ('state', 'progress', 'num_seeds', 'num_leechs', 'downloaded', 'uploaded',
            'amount_left', 'save_path', 'content_path')
    done = t['progress'] >= 1 and t['amount_left'] == 0 and t['state'] in QB_DONE
    info = {k: t.get(k) for k in keys}
    if not links:
        return done, t['progress'], json.dumps(info)
    # Connection type of each peer: "BT" is TCP, "\u03bcTP" (mu TP) is uTP.
    peers = json.loads(http(url + '/api/v2/sync/torrentPeers?hash=' + t['hash']))
    info['links'] = sorted(p.get('connection', '') for p in peers.get('peers', {}).values())
    return done, t['progress'], json.dumps(info)


# --- libtorrent status file -------------------------------------------------

def lt_status(path):
    try:
        with open(path) as f:
            s = json.load(f)
    except (OSError, ValueError):
        return None, 0, 'no status yet'
    if s['error']:
        raise RuntimeError('libtorrent error: %s' % s['error'])
    if time.time() - s['time'] > 30:
        raise RuntimeError('libtorrent status is stale: the client hangs or died')
    done = s['progress'] >= 1 and s['seeding']
    return done, s['progress'], json.dumps(s)


# --- EZIO --------------------------------------------------------------------

def ezio_stub(addr):
    import grpc
    import ezio_pb2_grpc
    return ezio_pb2_grpc.EZIOStub(grpc.insecure_channel(addr))


def ezio_add(addr, torrent, save_path, seed=False):
    import ezio_pb2
    r = ezio_pb2.AddRequest(save_path=save_path, seeding_mode=seed,
                            max_uploads=4, max_connections=8)
    with open(torrent, 'rb') as f:
        r.torrent = f.read()
    stub = ezio_stub(addr)
    started = time.time()
    stub.AddTorrent(r, timeout=30)
    return started


def ezio_shutdown(addr):
    import grpc
    import ezio_pb2
    try:
        ezio_stub(addr).Shutdown(ezio_pb2.Empty(), timeout=10)
    except grpc.RpcError as e:
        # The server can close the channel before it answers.
        print('shutdown: %s' % e.code())


def ezio_status(addr):
    import ezio_pb2
    ts = ezio_stub(addr).GetTorrentStatus(ezio_pb2.UpdateRequest(), timeout=10).torrents
    if len(ts) != 1:
        return None, 'torrents: %d' % len(ts), ''
    t = list(ts.values())[0]
    done = t.is_finished and t.progress >= 1
    return done, t.progress, 'progress=%.4f peers=%d done=%d total=%d' % (
        t.progress, t.num_peers, t.total_done, t.total)


# --- wait --------------------------------------------------------------------

STATUS = {'lt': lt_status, 'tr': tr_status, 'qb': qb_status, 'ezio': ezio_status,
          'a2': a2_status}


def wait(client, endpoint, timeout, label, watch=()):
    """Wait until the client is complete. Each (client, endpoint) of WATCH is
    asked too, so that an error of the other side stops the wait at once."""
    fn = STATUS[client]
    start = time.monotonic()
    last = -100.0
    detail = ''
    while True:
        el = time.monotonic() - start
        try:
            done, progress, detail = fn(endpoint)
        except (OSError, urllib.error.URLError) as e:
            done, progress, detail = None, 0, 'not reachable: %s' % e
        for wc, we in watch:
            try:
                STATUS[wc](we)
            except (OSError, urllib.error.URLError):
                pass
        if done:
            print('%s complete after %.1f s: %s' % (label, el, detail), flush=True)
            return
        if el - last >= 10:
            last = el
            print('%s %.0f s: %s' % (label, el, detail), flush=True)
        if el > timeout:
            sys.exit('%s: timeout after %.0f s: %s' % (label, el, detail))
        time.sleep(1)


def ping(client, endpoint):
    try:
        if client == 'tr':
            tr_rpc(endpoint, 'session-get')
        elif client == 'qb':
            http(endpoint + '/api/v2/app/version', timeout=5)
        elif client == 'a2':
            a2_rpc(endpoint, 'aria2.getVersion')
        elif client == 'ezio':
            import ezio_pb2
            ezio_stub(endpoint).GetTorrentStatus(ezio_pb2.UpdateRequest(), timeout=5)
        else:
            sys.exit('ping: unknown client %s' % client)
    except Exception as e:  # noqa: BLE001 - any failure means not ready yet
        sys.exit('not ready: %s' % e)


# qBittorrent preference bittorrent_protocol.
QB_PROTOCOLS = {0: 'TCP and uTP', 1: 'TCP', 2: 'uTP'}

# qBittorrent preference disk_io_type.
QB_DISK_IO = {0: 'default (mmap with libtorrent 2.x on Linux)', 1: 'mmap', 2: 'posix (pread/pwrite)',
              3: 'simple pread/pwrite'}


def qb_info(url):
    ver = http(url + '/api/v2/app/version').decode()
    build = json.loads(http(url + '/api/v2/app/buildInfo'))
    prefs = json.loads(http(url + '/api/v2/app/preferences'))
    dio = prefs.get('disk_io_type')
    proto = prefs.get('bittorrent_protocol')
    print('qBittorrent %s, libtorrent %s, disk_io_type %s = %s, bittorrent_protocol %s = %s' % (
        ver, build.get('libtorrent'), dio, QB_DISK_IO.get(dio, 'unknown'),
        proto, QB_PROTOCOLS.get(proto, 'unknown')))


def info_hash(torrent):
    import hashlib
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from verify import bdecode
    with open(torrent, 'rb') as f:
        data = f.read()
    # The info dict is the bencoded value after the "4:info" key.
    i = data.index(b'4:info') + 6
    _, j = bdecode(data, i)
    print(hashlib.sha1(data[i:j]).hexdigest())


def check_torrent(torrent, url):
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from verify import bdecode
    with open(torrent, 'rb') as f:
        meta, _ = bdecode(f.read())
    urls = set()
    if b'announce' in meta:
        urls.add(meta[b'announce'].decode())
    for tier in meta.get(b'announce-list', []):
        urls.update(u.decode() for u in tier)
    for key in (b'url-list', b'httpseeds', b'nodes'):
        if key in meta:
            sys.exit('torrent has %s: %r' % (key.decode(), meta[key]))
    if urls != {url}:
        sys.exit('torrent trackers %s, expected only %s' % (sorted(urls), url))
    print('torrent tracker: %s only; private flag: %s' % (
        url, meta[b'info'].get(b'private', 0)))


def loopback(host):
    """Loopback or the swarm address of the dummy interface."""
    host = host.strip('[]').split('%')[0]
    if host in ('*', '0.0.0.0', '::', '::1', SWARM_IP):
        return True
    if host.startswith('::ffff:'):
        host = host[7:]
    return host.startswith('127.') or host == SWARM_IP


def netwatch(out, *pids):
    import re
    import subprocess
    pids = set(pids)
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    samples = bad = 0
    with open(out, 'w') as f:
        while not stop:
            text = subprocess.run(['ss', '-tunapH'], capture_output=True, text=True).stdout
            samples += 1
            for line in text.splitlines():
                procs = set(re.findall(r'pid=(\d+)', line))
                if not procs & pids:
                    continue
                cols = line.split()
                if len(cols) < 6:
                    continue
                peer = cols[5].rsplit(':', 1)[0]
                if not loopback(peer):
                    bad += 1
                    f.write(line + '\n')
                    f.flush()
            time.sleep(0.5)
    print('netwatch: %d samples, %d sockets outside loopback' % (samples, bad))


def main():
    cmd, a = sys.argv[1], sys.argv[2:]
    if cmd == 'lt-run':
        lt_run(*a)
    elif cmd == 'tr-add':
        tr_add(a[0], a[1], a[2], len(a) > 3 and a[3] == 'verify')
    elif cmd == 'qb-add':
        qb_add(*a)
    elif cmd == 'ezio-add':
        ezio_add(a[0], a[1], a[2], len(a) > 3 and a[3] == 'seed')
    elif cmd == 'ezio-shutdown':
        ezio_shutdown(a[0])
    elif cmd == 'wait':
        wait(a[0], a[1], float(a[2]), a[3], list(zip(a[4::2], a[5::2])))
    elif cmd == 'ping':
        ping(a[0], a[1])
    elif cmd == 'qb-info':
        qb_info(a[0])
    elif cmd == 'check-torrent':
        check_torrent(*a)
    elif cmd == 'netwatch':
        netwatch(*a)
    elif cmd == 'info-hash':
        info_hash(a[0])
    else:
        sys.exit('unknown command: %s' % cmd)


if __name__ == '__main__':
    main()
