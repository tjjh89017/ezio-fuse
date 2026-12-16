#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Temporary benchmark: restore and seed with native EZIO, libtorrent and
# qBittorrent on ezio-fuse, and libtorrent on a plain ext4 directory.
# Usage (root): bench-ezio.sh STORAGE KIND
#   STORAGE  tmpfs or disk: where the image of the side under test lives
#   KIND     small (1 to 64 KiB extents, 1 KiB aligned) or large (4 to 64 MiB)
# Environment: EZIO_FUSE_BIN, EZIO_BIN, EZIO_SRC, LOG_DIR, REPS, QUICK, DIAG.
set -euo pipefail

STORAGE=${1:?usage: bench-ezio.sh tmpfs|disk small|large}
KIND=${2:?usage: bench-ezio.sh tmpfs|disk small|large}
REPS=${REPS:-5}
QUICK=${QUICK:-0}
DIAG=${DIAG:-1}

FAST=/run/bench-fast
DISK_BASE=/var/tmp
# The temporary disk of a runner, when it has one, is the larger disk.
if [[ -d /mnt ]] && (($(df -k --output=avail /mnt | tail -n 1) > $(df -k --output=avail /var/tmp | tail -n 1))); then
	DISK_BASE=/mnt
fi
if [[ $STORAGE == tmpfs ]]; then
	WORK_DIR=$FAST/work
else
	WORK_DIR=$DISK_BASE/bench-work
fi
mkdir -p "$FAST"
avail_mib=$(awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo)
disk_mib=$(($(df -k --output=avail "$DISK_BASE" | tail -n 1) / 1024))
# Memory that tmpfs holds at once: tmpfs 3.1 images (source, plain ext4,
# target), disk 2 images (source and the target of the fixed leecher).
if [[ $STORAGE == tmpfs ]]; then
	size_mib=$((avail_mib * 15 / 100))
else
	size_mib=$((avail_mib * 25 / 100))
	((size_mib < disk_mib / 5)) || size_mib=$((disk_mib / 5))
fi
((size_mib < 4096)) || size_mib=4096
if ((QUICK)); then
	size_mib=256
	REPS=1
fi
mount -t tmpfs -o "size=$((size_mib * 33 / 10 + 1024))M" bench-fast "$FAST"
mkdir -p "$WORK_DIR"
export WORK_DIR
# shellcheck source=../../tests/e2e/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../tests/e2e/lib.sh"
UNDO+=("umount $FAST" "rm -rf $DISK_BASE/bench-work")
PY=$E2E_DIR/bt.py
H=$FAST/helpers
mkdir -p "$H"
CSV=$LOG_DIR/results.csv
SIZE=$((size_mib * 1048576))

need_root
need_cmd mkfs.ext4 opentracker python3 qbittorrent-nox taskset losetup
exec > >(tee "$LOG_DIR/bench.out") 2>&1

# --- Platform -------------------------------------------------------------
n=$(nproc)
if ((n >= 4)); then
	PEER_CPUS=0-$((n / 2 - 1))
	TEST_CPUS=$((n / 2))-$((n - 1))
else
	PEER_CPUS=0-$((n - 1))
	TEST_CPUS=$PEER_CPUS
fi
{
	echo "storage $STORAGE, kind $KIND, image $size_mib MiB, reps $REPS, quick $QUICK"
	echo "work dir $WORK_DIR on $(findmnt -n -o SOURCE,FSTYPE -T "$WORK_DIR" | tr -s ' ')"
	echo "fixed peer CPUs $PEER_CPUS, side under test CPUs $TEST_CPUS"
	uname -a
	grep PRETTY_NAME /etc/os-release
	lscpu | grep -E '^(Model name|CPU\(s\)|Thread|Core|Socket|Vendor ID|CPU max MHz)'
	lscpu -e=CPU,CORE,SOCKET
	cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2> /dev/null || echo "governor: none"
	free -m
	df -h / "$DISK_BASE" "$FAST"
	lsblk -d -o NAME,MODEL,SIZE,ROTA,TYPE
	uptime
	python3 -c 'import libtorrent as lt; print("python3-libtorrent", lt.__version__)'
	echo "EZIO $("$EZIO_BIN" --version 2>&1 | head -n 1), commit $(git -C "$EZIO_SRC" rev-parse HEAD)"
	echo "EZIO links $(ldd "$EZIO_BIN" | grep -o 'libtorrent-rasterbar[^ ]*')"
	dpkg-query -W libtorrent-rasterbar2.0t64 libtorrent-rasterbar2.0 qbittorrent-nox python3-libtorrent 2> /dev/null || true
	qbittorrent-nox --version 2>&1 | head -n 1
	"$EZIO_FUSE_BIN" --version
	"$EZIO_BIN" --help 2>&1 | grep -E 'cache-size|aio-threads'
} | tee "$LOG_DIR/platform.txt"

# --- Helpers in Python ----------------------------------------------------
# gen.py KIND SIZE IMAGE INFO SEED: a sparse source image with random
# extents, and a partclone torrent.info with 16 MiB piece hashes.
cat > "$H/gen.py" << 'EOF'
import hashlib, os, random, sys
kind, size, img, info, seed = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5])
rng = random.Random(seed)
PIECE = 16 << 20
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
EOF

# files.py put|check INFO SOURCE DIR: copy each extent of SOURCE to
# DIR/<name>, or compare each file of DIR with SOURCE.
cat > "$H/files.py" << 'EOF'
import os, re, sys
cmd, info, src, d = sys.argv[1:5]
text = open(info).read()
ext = list(zip(re.findall(r'^offset: (.*)$', text, re.M), re.findall(r'^length: (.*)$', text, re.M)))
bad = 0
with open(src, 'rb') as s:
    for name, ln in ext:
        o, n = int(name, 16), int(ln, 16)
        s.seek(o)
        want = s.read(n)
        p = os.path.join(d, name)
        if cmd == 'put':
            with open(p, 'wb') as f:
                f.write(want)
        else:
            with open(p, 'rb') as f:
                got = f.read()
            if got != want:
                bad += 1
                if bad <= 5:
                    print('differs: %s (size %d, expected %d)' % (name, len(got), n))
if cmd == 'check':
    print('files checked %d, bad %d' % (len(ext), bad))
    sys.exit(1 if bad else 0)
EOF

# ltc.py TORRENT SAVE PORT STATUS: the libtorrent session of bt.py lt-run
# (TCP only), with a status every 50 ms and the time of the add and of the
# finish, so that a download time is exact to 0.1 s.
cat > "$H/ltc.py" << 'EOF'
import json, os, signal, sys, time
import libtorrent as lt
torrent, save, port, status = sys.argv[1:5]
ip = os.environ.get('SWARM_IP', '127.0.0.1')
stop = []
signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
c = lt.alert_category
settings = {
    'listen_interfaces': '%s:%d' % (ip, int(port)), 'outgoing_interfaces': ip,
    'enable_dht': False, 'enable_lsd': False, 'enable_upnp': False, 'enable_natpmp': False,
    'allow_multiple_connections_per_ip': True,
    'alert_mask': c.error | c.status | c.storage | c.tracker,
    'user_agent': 'ezio-fuse-bench',
    'enable_outgoing_tcp': True, 'enable_incoming_tcp': True,
    'enable_outgoing_utp': False, 'enable_incoming_utp': False,
}
ses = lt.session(settings, 0)
got = ses.get_settings()
print('libtorrent %s settings: %s' % (lt.__version__, json.dumps({k: got.get(k) for k in (
    'aio_threads', 'hashing_threads', 'disk_write_mode', 'disk_io_write_mode', 'disk_io_read_mode',
    'max_queued_disk_bytes', 'send_buffer_watermark', 'connections_limit', 'file_pool_size',
    'enable_outgoing_utp', 'checking_mem_usage')})), flush=True)
atp = lt.add_torrent_params()
atp.ti = lt.torrent_info(torrent)
atp.save_path = save
added = time.time()
h = ses.add_torrent(atp)
st = {'added': added, 'finished': None, 'seeding': False, 'error': ''}
while not stop:
    for a in ses.pop_alerts():
        print('%.3f alert %s: %s' % (time.time(), type(a).__name__, a.message()), flush=True)
    s = h.status()
    if s.is_seeding and st['finished'] is None:
        st['finished'] = time.time()
    st.update(seeding=bool(s.is_seeding), progress=s.progress, state=str(s.state),
              error=s.errc.message() if s.errc.value() else '', time=time.time())
    with open(status + '.tmp', 'w') as f:
        json.dump(st, f)
    os.replace(status + '.tmp', status)
    time.sleep(0.05)
ses.remove_torrent(h)
end = time.monotonic() + 30
removed = False
while not removed and time.monotonic() < end:
    ses.wait_for_alert(500)
    removed = any(isinstance(a, lt.torrent_removed_alert) for a in ses.pop_alerts())
del ses
print('session closed', flush=True)
EOF

# done.py CLIENT ENDPOINT TIMEOUT: poll every 0.1 s until the torrent is
# complete; print the time of completion. lt reads the status of ltc.py;
# ezio and qb use the status functions of bt.py.
cat > "$H/done.py" << 'EOF'
import json, os, sys, time
sys.path.insert(0, os.environ['E2E_DIR'])
import bt
client, ep, timeout = sys.argv[1], sys.argv[2], float(sys.argv[3])
end = time.time() + timeout
while time.time() < end:
    if client == 'lt':
        try:
            s = json.load(open(ep))
        except (OSError, ValueError):
            s = {}
        if s.get('error'):
            sys.exit('libtorrent error: %s' % s['error'])
        if s.get('finished'):
            print('%.3f' % s['finished'])
            sys.exit(0)
    else:
        try:
            done, _, _ = bt.STATUS[client](ep)
        except OSError:
            done = False
        except Exception as e:  # not reachable yet
            done = False
        if done:
            print('%.3f' % time.time())
            sys.exit(0)
    time.sleep(0.1)
sys.exit('timeout: %s %s' % (client, ep))
EOF

# fusediag.py LOG: request sizes and requests in flight from a --debug log.
cat > "$H/fusediag.py" << 'EOF'
import collections, re, sys
rx = re.compile(r'rx (\d+): (READ|WRITE) n(\d+) \{Fh \d+ \[\d+ \+(\d+)\)')
tx = re.compile(r'tx (\d+): ')
sizes = {'READ': collections.Counter(), 'WRITE': collections.Counter()}
open_req, per_node = {}, collections.Counter()
peak = collections.Counter()
peak_node = collections.Counter()
for line in open(sys.argv[1], errors='replace'):
    m = rx.search(line)
    if m:
        u, op, node, size = m.group(1), m.group(2), m.group(3), int(m.group(4))
        sizes[op][size] += 1
        open_req[u] = (op, node)
        per_node[(op, node)] += 1
        inflight = collections.Counter(o for o, _ in open_req.values())
        peak[op] = max(peak[op], inflight[op])
        peak_node[op] = max(peak_node[op], per_node[(op, node)])
        continue
    m = tx.search(line)
    if m and m.group(1) in open_req:
        op, node = open_req.pop(m.group(1))
        per_node[(op, node)] -= 1
for op, c in sizes.items():
    n = sum(c.values())
    if not n:
        continue
    total = sum(k * v for k, v in c.items())
    top = ', '.join('%d KiB x%d' % (k // 1024, v) for k, v in c.most_common(5))
    print('%s: %d requests, mean %.1f KiB, most common: %s; peak in flight %d, peak in flight on one inode %d'
          % (op, n, total / n / 1024, top, peak[op], peak_node[op]))
EOF

# summary.py CSV: medians and ranges per variant, ratio to native EZIO.
cat > "$H/summary.py" << 'EOF'
import csv, statistics, sys
rows = list(csv.DictReader(open(sys.argv[1])))
def med(v):
    return statistics.median(v) if v else float('nan')
for direction in ('restore', 'seed'):
    sel = [r for r in rows if r['dir'] == direction]
    if not sel:
        continue
    variants = list(dict.fromkeys(r['variant'] for r in sel))
    def rate(r, durable=False):
        t = float(r['dl_s']) + (float(r['stop_s']) + float(r['sync_s']) if durable else 0)
        return int(r['bytes']) / t / 1e6
    base = med([rate(r) for r in sel if r['variant'] == 'ezio'])
    base_d = med([rate(r, True) for r in sel if r['variant'] == 'ezio'])
    print('\n#### %s, %s, %s\n' % (direction, rows[0]['storage'], rows[0]['kind']))
    print('| variant | n | download MB/s median (range) | ratio | until durable MB/s (range) | ratio | download s | stop s | sync s | client CPU s | ezio-fuse CPU s | fixed peer CPU s | client peak MiB | ezio-fuse peak MiB | fixed peer peak MiB | check |')
    print('|' + ' --- |' * 16)
    for v in variants:
        rs = [r for r in sel if r['variant'] == v]
        a = [rate(r) for r in rs]
        d = [rate(r, True) for r in rs]
        def m(k, scale=1.0):
            vals = [float(r[k]) * scale for r in rs if r[k] != '']
            return '%.1f' % med(vals) if vals else '-'
        print('| %s | %d | %.0f (%.0f-%.0f) | %.2f | %.0f (%.0f-%.0f) | %.2f | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |' % (
            v, len(rs), med(a), min(a), max(a), med(a) / base, med(d), min(d), max(d), med(d) / base_d,
            m('dl_s'), m('stop_s'), m('sync_s'), m('client_cpu_s'), m('fuse_cpu_s'), m('peer_cpu_s'),
            m('client_hwm_kb', 1 / 1024), m('fuse_hwm_kb', 1 / 1024), m('peer_hwm_kb', 1 / 1024),
            ','.join(sorted(set(r['check'] for r in rs)))))
EOF
export E2E_DIR

# --- gRPC modules of EZIO for bt.py -----------------------------------------
mkdir -p "$H/py"
python3 -m grpc_tools.protoc -I "$EZIO_SRC" --python_out="$H/py" --grpc_python_out="$H/py" "$EZIO_SRC/ezio.proto"
export PYTHONPATH=$H/py

# --- Swarm: a dummy interface and opentracker, as transfer.sh does ---------
SWARM_IP=10.234.0.1
export SWARM_IP
TRACKER_PORT=6979
ip link add bench-ezio type dummy
UNDO+=("ip link del bench-ezio")
ip addr add "$SWARM_IP/32" dev bench-ezio
ip link set bench-ezio up

# --- Data -------------------------------------------------------------------
log "=== data: $KIND extents, image $size_mib MiB"
SRC_IMG=$FAST/src.img
python3 "$H/gen.py" "$KIND" "$SIZE" "$SRC_IMG" "$FAST/torrent.info" 1 | tee "$LOG_DIR/data.txt"
TORRENT=$FAST/sda1.torrent
python3 "$EZIO_SRC/utils/partclone_create_torrent.py" -p sda1 -c bench \
	-t "http://$SWARM_IP:$TRACKER_PORT/announce" -i "$FAST/torrent.info" -o "$TORRENT"
python3 "$E2E_DIR/verify.py" extents "$TORRENT" | tee -a "$LOG_DIR/data.txt"
BYTES=$(python3 -c 'import sys; sys.path.insert(0, sys.argv[2]); import verify; print(sum(n for _, n in verify.extents(sys.argv[1])[1]))' "$TORRENT" "$E2E_DIR")
truncate -s "$SIZE" "$FAST/zero.img"
new_loop SRC_DEV "$SRC_IMG"
# The side under test seeds from its storage.
if [[ $STORAGE == disk ]]; then
	cp --sparse=always "$SRC_IMG" "$WORK_DIR/src.img"
	new_loop TEST_SRC_DEV "$WORK_DIR/src.img"
else
	TEST_SRC_DEV=$SRC_DEV
fi
# A plain ext4 with one file per extent, for the plain seeder.
PLAIN_MIB=$((size_mib * 12 / 10 + 64))
truncate -s "${PLAIN_MIB}M" "$WORK_DIR/plain-src.img"
new_loop PLAIN_SRC_DEV "$WORK_DIR/plain-src.img"
mkfs.ext4 -F -q -E lazy_itable_init=0,lazy_journal_init=0 "$PLAIN_SRC_DEV"
mkdir -p "$WORK_DIR/plainseed"
mount "$PLAIN_SRC_DEV" "$WORK_DIR/plainseed"
mkdir -p "$WORK_DIR/plainseed/sda1"
python3 "$H/files.py" put "$FAST/torrent.info" "$SRC_IMG" "$WORK_DIR/plainseed/sda1"
umount "$WORK_DIR/plainseed"

INFO_HASH=$(python3 "$PY" info-hash "$TORRENT")
mkdir -p "$FAST/tracker"
echo "$INFO_HASH" > "$FAST/tracker/whitelist.txt"
chmod 755 "$FAST/tracker"
chmod 644 "$FAST/tracker/whitelist.txt"
opentracker -i "$SWARM_IP" -p "$TRACKER_PORT" -d "$FAST/tracker" -w /whitelist.txt \
	> "$LOG_DIR/tracker.log" 2>&1 &
PIDS+=("$!")
sleep 2
log "torrent $INFO_HASH, $BYTES bytes"
echo "storage,kind,dir,variant,rep,bytes,dl_s,stop_s,sync_s,client_cpu_s,client_hwm_kb,fuse_cpu_s,fuse_hwm_kb,peer_cpu_s,peer_hwm_kb,check" > "$CSV"

# --- Process helpers ----------------------------------------------------------
# cpu PID: user + system seconds of a running process; empty without one.
cpu() {
	[[ -n $1 && -r /proc/$1/stat ]] || return 0
	awk -v t="$(getconf CLK_TCK)" '{sub(/.*\) /, ""); printf "%.2f", ($12 + $13) / t}' "/proc/$1/stat"
}
hwm() {
	[[ -n $1 && -r /proc/$1/status ]] || return 0
	awk '/^VmHWM:/ {print $2}' "/proc/$1/status"
}
sub() { python3 -c 'import sys; print("%.3f" % (float(sys.argv[1]) - float(sys.argv[2])) if sys.argv[1] and sys.argv[2] else "")' "$1" "$2"; }
now() { date +%s.%N; }

# finewait PID TIMEOUT DESC: wait_exit of lib.sh with a 10 ms poll, so
# that a stop or sync time is not rounded up to 0.5 s.
finewait() {
	local end=$((SECONDS + $2))
	while alive "$1"; do
		((SECONDS < end)) || die "$3 did not exit within $2 s"
		sleep 0.01
	done
	EXIT_RC=0
	wait "$1" || EXIT_RC=$?
}
# fuse_stop NAME: stop_fuse of lib.sh with finewait.
fuse_stop() {
	kill -TERM "${FUSE_PID[$1]}"
	finewait "${FUSE_PID[$1]}" 120 "ezio-fuse $1"
	((EXIT_RC == 0)) || die "ezio-fuse $1 exited with $EXIT_RC"
	! is_mounted "${FUSE_MNT[$1]}" || die "ezio-fuse $1 left its mount"
}
# ezio_start VAR CPUS INDEX: native EZIO on CPUS; its gRPC on port 50060+INDEX.
ezio_start() {
	local var=$1 cpus=$2 idx=$3 name=$4
	taskset -c "$cpus" "$EZIO_BIN" --listen "127.0.0.1:$((50060 + idx))" --port "$((6890 + idx))" \
		--allow-multiple-connections-per-ip < /dev/null > "$LOG_DIR/$name.log" 2>&1 &
	PIDS+=("$!")
	printf -v "$var" '%s' "$!"
	wait_until 60 "EZIO $name gRPC" python3 "$PY" ping ezio "127.0.0.1:$((50060 + idx))"
}
ezio_stop() {
	python3 "$PY" ezio-shutdown "127.0.0.1:$((50060 + $2))" > /dev/null 2>&1 || true
	finewait "$1" 120 "EZIO"
}
lt_start() {
	local var=$1 save=$2 idx=$3 name=$4
	rm -f "$FAST/$name.json"
	taskset -c "$TEST_CPUS" python3 -u "$H/ltc.py" "$TORRENT" "$save" "$((6890 + idx))" "$FAST/$name.json" \
		< /dev/null > "$LOG_DIR/$name.log" 2>&1 &
	PIDS+=("$!")
	printf -v "$var" '%s' "$!"
}
lt_stop() {
	kill -TERM "$1"
	finewait "$1" 120 "libtorrent"
}
# The qBittorrent profile of transfer.sh: TCP only, no partial names.
qb_start() {
	local var=$1 save=$2 dir=$FAST/qb
	rm -rf "$dir"
	mkdir -p "$dir/qBittorrent/config"
	cat > "$dir/qBittorrent/config/qBittorrent.conf" << EOF
[LegalNotice]
Accepted=true

[BitTorrent]
Session\Port=6892
Session\BTProtocol=TCP
Session\UseRandomPort=false
Session\InterfaceAddress=$SWARM_IP
Session\IPFilteringEnabled=false
Session\AddTrackersEnabled=false
Session\DefaultSavePath=$save
Session\TempPathEnabled=false
Session\AddExtensionToIncompleteFiles=false
Session\Preallocation=false
Session\DHTEnabled=false
Session\LSDEnabled=false
Session\PeXEnabled=false
Session\MultiConnectionsPerIp=true
Session\QueueingSystemEnabled=false
Session\GlobalMaxRatio=-1
Session\TorrentContentLayout=Original

[Preferences]
WebUI\Address=127.0.0.1
WebUI\Port=8182
WebUI\LocalHostAuth=false
WebUI\CSRFProtection=false
WebUI\HostHeaderValidation=false
Connection\UPnP=false
General\UseRandomPort=false

[Network]
PortForwardingEnabled=false
EOF
	local extra=()
	grep -q -- --confirm-legal-notice < <(qbittorrent-nox --help 2>&1) && extra=(--confirm-legal-notice)
	taskset -c "$TEST_CPUS" qbittorrent-nox --profile="$dir" "${extra[@]}" < /dev/null > "$LOG_DIR/qb.log" 2>&1 &
	PIDS+=("$!")
	printf -v "$var" '%s' "$!"
	wait_until 60 "qBittorrent WebUI" python3 "$PY" ping qb http://127.0.0.1:8182
}
fuse_start() {
	FUSE_PREFIX=(taskset -c "$TEST_CPUS")
	start_fuse "$@"
}
detach() {
	losetup -d "$1"
}
row() {
	local IFS=,
	echo "$*" >> "$CSV"
}

# --- Restore: the fixed seeder is native EZIO on the source in tmpfs --------
# restore_run VARIANT REP [debug]
restore_run() {
	local v=$1 rep=$2 debug=${3:-} W=$WORK_DIR/r tgt tdev cpid fpid='' speer t0 t1 t2 t3 c0 f0 p0 chk=ok
	local dbg=()
	[[ -z $debug ]] || dbg=(--debug)
	rm -rf "$W"
	mkdir -p "$W/leech"
	tgt=$WORK_DIR/tgt.img
	rm -f "$tgt"
	if [[ $v == lt-plain ]]; then
		truncate -s "${PLAIN_MIB}M" "$tgt"
		new_loop tdev "$tgt"
		mkfs.ext4 -F -q -E lazy_itable_init=0,lazy_journal_init=0 "$tdev"
		mount -o noatime "$tdev" "$W/leech"
		MOUNTS+=("$W/leech")
	else
		truncate -s "$SIZE" "$tgt"
		new_loop tdev "$tgt"
	fi
	drop_caches
	ezio_start speer "$PEER_CPUS" 1 peer-seeder
	python3 "$PY" ezio-add 127.0.0.1:50061 "$TORRENT" "$SRC_DEV" seed > /dev/null
	python3 "$H/done.py" ezio 127.0.0.1:50061 120 > /dev/null
	case $v in
	ezio)
		ezio_start cpid "$TEST_CPUS" 2 test-ezio
		c0=$(cpu "$cpid") p0=$(cpu "$speer") t0=$(now)
		python3 "$PY" ezio-add 127.0.0.1:50062 "$TORRENT" "$tdev" > /dev/null
		t1=$(python3 "$H/done.py" ezio 127.0.0.1:50062 1800)
		;;
	lt-fuse | qb-fuse)
		fuse_start leech "$tdev" "$W/leech/sda1" --rw "${dbg[@]}"
		fpid=${FUSE_PID[leech]}
		if [[ $v == lt-fuse ]]; then
			lt_start cpid "$W/leech" 2 lt-leech
			p0=$(cpu "$speer") f0=$(cpu "$fpid") c0=0
			wait_until 60 "libtorrent add" test -s "$FAST/lt-leech.json"
			t0=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["added"])' "$FAST/lt-leech.json")
			t1=$(python3 "$H/done.py" lt "$FAST/lt-leech.json" 1800)
		else
			qb_start cpid "$W/leech"
			c0=$(cpu "$cpid") p0=$(cpu "$speer") f0=$(cpu "$fpid") t0=$(now)
			python3 "$PY" qb-add http://127.0.0.1:8182 "$TORRENT" "$W/leech" > /dev/null
			t1=$(python3 "$H/done.py" qb http://127.0.0.1:8182 1800)
		fi
		;;
	lt-plain)
		lt_start cpid "$W/leech" 2 lt-leech
		p0=$(cpu "$speer") c0=0
		wait_until 60 "libtorrent add" test -s "$FAST/lt-leech.json"
		t0=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["added"])' "$FAST/lt-leech.json")
		t1=$(python3 "$H/done.py" lt "$FAST/lt-leech.json" 1800)
		;;
	esac
	local ccpu fcpu pcpu chwm fhwm phwm
	ccpu=$(sub "$(cpu "$cpid")" "$c0") pcpu=$(sub "$(cpu "$speer")" "$p0")
	fcpu=$(sub "$(cpu "$fpid")" "${f0:-}")
	chwm=$(hwm "$cpid") fhwm=$(hwm "$fpid") phwm=$(hwm "$speer")
	# Stop the client: it closes its files. Then make the data durable.
	case $v in
	ezio) ezio_stop "$cpid" 2 ;;
	qb-fuse)
		kill -TERM "$cpid"
		finewait "$cpid" 120 qBittorrent
		;;
	*) lt_stop "$cpid" ;;
	esac
	t2=$(now)
	case $v in
	ezio) python3 -c 'import os, sys; fd = os.open(sys.argv[1], os.O_RDWR); os.fsync(fd)' "$tdev" ;;
	lt-plain) sync -f "$W/leech" ;;
	*) fuse_stop leech ;;
	esac
	t3=$(now)
	ezio_stop "$speer" 1
	if [[ -n $debug ]]; then
		python3 "$H/fusediag.py" "$LOG_DIR/fuse-leech.log" | tee -a "$LOG_DIR/fusediag.txt"
		rm -f "$LOG_DIR/fuse-leech.log"
	fi
	drop_caches
	if [[ $v == lt-plain ]]; then
		python3 "$H/files.py" check "$FAST/torrent.info" "$SRC_IMG" "$W/leech/sda1" > "$LOG_DIR/check.txt" 2>&1 || chk=FAIL
		umount "$W/leech"
	else
		python3 "$E2E_DIR/verify.py" compare "$TORRENT" "$SRC_IMG" "$tdev" "$FAST/zero.img" > "$LOG_DIR/check.txt" 2>&1 || chk=FAIL
	fi
	[[ $chk == ok ]] || {
		cat "$LOG_DIR/check.txt"
		fail "restore $v rep $rep: the target differs from the source"
	}
	detach "$tdev"
	rm -f "$tgt"
	[[ -z $debug ]] || return 0
	row "$STORAGE" "$KIND" restore "$v" "$rep" "$BYTES" "$(sub "$t1" "$t0")" "$(sub "$t2" "$t1")" "$(sub "$t3" "$t2")" \
		"$ccpu" "$chwm" "$fcpu" "$fhwm" "$pcpu" "$phwm" "$chk"
	log "restore $v rep $rep: download $(sub "$t1" "$t0") s, stop $(sub "$t2" "$t1") s, sync $(sub "$t3" "$t2") s, check $chk"
}

# --- Seed: the fixed leecher is native EZIO to a target in tmpfs ------------
seed_run() {
	local v=$1 rep=$2 debug=${3:-} W=$WORK_DIR/s tdev cpid fpid='' lpeer t0 t1 c0 f0='' p0 chk=ok
	local dbg=()
	[[ -z $debug ]] || dbg=(--debug)
	rm -rf "$W"
	mkdir -p "$W/seed"
	rm -f "$FAST/tgt.img"
	truncate -s "$SIZE" "$FAST/tgt.img"
	new_loop tdev "$FAST/tgt.img"
	case $v in
	ezio)
		ezio_start cpid "$TEST_CPUS" 2 test-ezio
		python3 "$PY" ezio-add 127.0.0.1:50062 "$TORRENT" "$TEST_SRC_DEV" seed > /dev/null
		python3 "$H/done.py" ezio 127.0.0.1:50062 600 > /dev/null
		;;
	lt-fuse)
		fuse_start seed "$TEST_SRC_DEV" "$W/seed/sda1" --ro "${dbg[@]}"
		fpid=${FUSE_PID[seed]}
		lt_start cpid "$W/seed" 2 lt-seed
		python3 "$H/done.py" lt "$FAST/lt-seed.json" 1800 > /dev/null
		;;
	lt-plain)
		mount -o noatime "$PLAIN_SRC_DEV" "$W/seed"
		MOUNTS+=("$W/seed")
		lt_start cpid "$W/seed" 2 lt-seed
		python3 "$H/done.py" lt "$FAST/lt-seed.json" 1800 > /dev/null
		;;
	esac
	# The seeder has checked its data; the transfer starts with cold caches.
	drop_caches
	ezio_start lpeer "$PEER_CPUS" 1 peer-leecher
	c0=$(cpu "$cpid") p0=$(cpu "$lpeer") f0=$(cpu "$fpid") t0=$(now)
	python3 "$PY" ezio-add 127.0.0.1:50061 "$TORRENT" "$tdev" > /dev/null
	t1=$(python3 "$H/done.py" ezio 127.0.0.1:50061 1800)
	local ccpu fcpu pcpu chwm fhwm phwm
	ccpu=$(sub "$(cpu "$cpid")" "$c0") pcpu=$(sub "$(cpu "$lpeer")" "$p0")
	fcpu=$(sub "$(cpu "$fpid")" "$f0")
	chwm=$(hwm "$cpid") fhwm=$(hwm "$fpid") phwm=$(hwm "$lpeer")
	ezio_stop "$lpeer" 1
	case $v in
	ezio) ezio_stop "$cpid" 2 ;;
	*) lt_stop "$cpid" ;;
	esac
	case $v in
	lt-fuse) fuse_stop seed ;;
	lt-plain) umount "$W/seed" ;;
	esac
	if [[ -n $debug ]]; then
		python3 "$H/fusediag.py" "$LOG_DIR/fuse-seed.log" | tee -a "$LOG_DIR/fusediag.txt"
		rm -f "$LOG_DIR/fuse-seed.log"
		detach "$tdev"
		return 0
	fi
	# The fixed leecher hashed every piece; a full compare is cheap on tmpfs.
	python3 "$E2E_DIR/verify.py" compare "$TORRENT" "$SRC_IMG" "$tdev" "$FAST/zero.img" > "$LOG_DIR/check.txt" 2>&1 || chk=FAIL
	[[ $chk == ok ]] || fail "seed $v rep $rep: the target of the fixed leecher differs"
	detach "$tdev"
	rm -f "$FAST/tgt.img"
	row "$STORAGE" "$KIND" seed "$v" "$rep" "$BYTES" "$(sub "$t1" "$t0")" 0 0 \
		"$ccpu" "$chwm" "$fcpu" "$fhwm" "$pcpu" "$phwm" "$chk"
	log "seed $v rep $rep: transfer $(sub "$t1" "$t0") s, check $chk"
}

# --- Runs: each repetition rotates the order of the variants ----------------
RESTORE=(ezio lt-fuse qb-fuse lt-plain)
SEED=(ezio lt-fuse lt-plain)
for ((rep = 1; rep <= REPS; rep++)); do
	for ((i = 0; i < ${#RESTORE[@]}; i++)); do
		restore_run "${RESTORE[$(((i + rep) % ${#RESTORE[@]}))]}" "$rep"
	done
done
for ((rep = 1; rep <= REPS; rep++)); do
	for ((i = 0; i < ${#SEED[@]}; i++)); do
		seed_run "${SEED[$(((i + rep) % ${#SEED[@]}))]}" "$rep"
	done
done
if ((DIAG)); then
	log "=== diagnostics: one lt-fuse restore and seed with --debug, not timed"
	echo "restore (WRITE), then seed (READ):" > "$LOG_DIR/fusediag.txt"
	restore_run lt-fuse 0 debug
	seed_run lt-fuse 0 debug
fi
python3 "$H/summary.py" "$CSV" | tee "$LOG_DIR/summary.md"
{
	echo
	echo 'FUSE requests of one lt-fuse run with --debug:'
	echo '```'
	cat "$LOG_DIR/fusediag.txt" 2> /dev/null || true
	echo '```'
	echo '```'
	cat "$LOG_DIR/platform.txt" "$LOG_DIR/data.txt"
	echo '```'
} >> "$LOG_DIR/summary.md"
