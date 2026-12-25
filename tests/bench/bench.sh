#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Benchmark of BitTorrent clients on ezio-fuse against native EZIO.
#
# Usage (root): bench.sh STORAGE KIND [TEST...]
#   STORAGE  tmpfs or disk: where the image of the side under test lives
#   KIND     small (1 to 64 KiB extents, 1 KiB aligned) or large (4 to 64 MiB)
#   TEST     restore, seed or both (default both)
# Environment (see also tests/e2e/lib.sh):
#   EZIO_SRC, EZIO_BIN  checkout of tjjh89017/ezio and its binary; required
#   QUICK=1      one repetition with a small image; its numbers are not reliable
#   REPS         repetitions of each setup (default 5)
#   DIAG=0       no extra runs that count the FUSE requests
#   COMMIT       commit under test, for the output
#   LT21_IMAGE   image that tests/e2e/libtorrent/build.sh made before the run
#
# The timed interval of both tests: it starts directly before the request that
# adds the torrent to the downloading client, and ends when a poll each 50 ms
# shows 100 % and the state of a seeder; qBittorrent renews its state each
# 250 ms. The add includes the parse of the
# torrent and never the start of a helper or of the client. The CPU time of the
# client starts with the interval too.
# The stop starts after the finish with a SIGTERM and ends with the process; a
# client that has a write queue writes it then. The sync starts there: fsync of
# the device, sync of the ext4, or the stop of ezio-fuse with its final sync.
#
# The setups run in turn with cold caches, in another order for each repetition.
# The other end is always native EZIO on tmpfs, on its own half of the CPUs.
# Output in LOG_DIR: result.json (its layout is in report.py) and summary.md.
# A speed never fails the run; a wrong byte does, and that run is not in a median.
set -euo pipefail

STORAGE=${1:?usage: bench.sh tmpfs|disk small|large [restore] [seed]}
KIND=${2:?usage: bench.sh tmpfs|disk small|large [restore] [seed]}
shift 2
TESTS=("$@")
(($#)) || TESTS=(restore seed)
REPS=${REPS:-5}
QUICK=${QUICK:-0}
DIAG=${DIAG:-1}
STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)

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
export WORK_DIR
BENCH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# This sets the cleanup trap, so it comes before every change of the system.
# shellcheck source=../e2e/lib.sh
source "$BENCH_DIR/../e2e/lib.sh"
# shellcheck source=../e2e/libtorrent/client.sh
source "$E2E_DIR/libtorrent/client.sh"
need_root
PY=$E2E_DIR/bt.py
CSV=$LOG_DIR/runs.csv
FACTS=$LOG_DIR/facts.tsv
rm -f "$LOG_DIR/summary.md" "$LOG_DIR/result.json" "$FACTS"

# One fact is one line of FACTS.
fact() { printf '%s\ts\t%s\n' "$1" "${2//$'\n'/ }" >> "$FACTS"; }
fact_number() { printf '%s\tn\t%s\n' "$1" "$2" >> "$FACTS"; }
fact_json() { printf '%s\tj\t%s\n' "$1" "$2" >> "$FACTS"; }
json_list() { python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@"; }

# report: write the output from the runs so far.
report() {
	fact_json failures "$(json_list "${FAILURES[@]}")"
	python3 "$BENCH_DIR/report.py" "$FACTS" "$CSV" "$LOG_DIR/result.json" "$LOG_DIR/summary.md"
}
# A failed job also reports the runs that it has.
UNDO+=("[[ -s $LOG_DIR/summary.md || ! -s $FACTS ]] || report"
	"! is_mounted $FAST || umount $FAST" "rm -rf $DISK_BASE/bench-work")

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
SIZE=$((size_mib * 1048576))
echo "test,setup,repetition,bytes,transfer_s,stop_s,sync_s,client_cpu_s,client_peak_kib,fuse_cpu_s,fuse_peak_kib,peer_cpu_s,peer_peak_kib,mapped,check,parse_s" > "$CSV"

# --- Setups -------------------------------------------------------------------
# NAME: client, storage and max_queued_disk_bytes ("-": the library default).
# The first setup is the baseline. The 1 MiB queue separates the disk I/O of
# libtorrent 2.1 from its larger queue; the 128 MiB queue is that of EZIO.
declare -A SETUPS=(
	[ezio]="ezio device -"
	[lt20-fuse]="libtorrent-2.0 ezio-fuse -"
	[lt21-pread-fuse]="libtorrent-2.1 ezio-fuse -"
	[lt21-pread-fuse-1m]="libtorrent-2.1 ezio-fuse 1048576"
	[lt20-fuse-128m]="libtorrent-2.0 ezio-fuse 134217728"
	[lt21-pread-plain]="libtorrent-2.1 directory -"
	[lt20-plain]="libtorrent-2.0 directory -"
	[qbittorrent-fuse]="qbittorrent ezio-fuse -"
)
SEED=(ezio lt20-fuse lt21-pread-fuse lt21-pread-fuse-1m lt20-fuse-128m lt21-pread-plain lt20-plain)
RESTORE=("${SEED[@]}" qbittorrent-fuse)
# Setups that also run once with --debug to count the FUSE requests.
DIAG_SETUPS=(lt20-fuse lt21-pread-fuse)

need_cmd mkfs.ext4 opentracker python3 qbittorrent-nox taskset losetup docker
for t in "${TESTS[@]}"; do
	[[ $t == restore || $t == seed ]] || die "unknown test: $t"
done
[[ $STORAGE == tmpfs || $STORAGE == disk ]] || die "unknown storage: $STORAGE"
[[ $KIND == small || $KIND == large ]] || die "unknown kind of extents: $KIND"
exec > >(tee "$LOG_DIR/bench.out") 2>&1

# --- Platform and versions ------------------------------------------------------
n=$(nproc)
if ((n >= 4)); then
	PEER_CPUS=0-$((n / 2 - 1))
	TEST_CPUS=$((n / 2))-$((n - 1))
else
	PEER_CPUS=0-$((n - 1))
	TEST_CPUS=$PEER_CPUS
fi
# The container has the CPUs of a host client. No seccomp and AppArmor filter
# and no log driver, because a client on the host has none of them.
LT21_OPTIONS=(--cpuset-cpus "$TEST_CPUS" --security-opt seccomp=unconfined
	--security-opt apparmor=unconfined --log-driver none)
lt21_version

{
	df -h / "$DISK_BASE" "$FAST"
	free -m
	lscpu
	lsblk -d -o NAME,MODEL,SIZE,ROTA,TYPE
	uptime
	dpkg-query -W libtorrent-rasterbar2.0t64 qbittorrent-nox python3-libtorrent docker-ce 2> /dev/null || true
	"$EZIO_BIN" --help 2>&1 || true
} > "$LOG_DIR/platform.txt"
fact mode "$( ((QUICK)) && echo quick || echo full)"
fact_number repetitions "$REPS"
fact source.commit "${COMMIT:-$(git -C "$REPO" rev-parse HEAD 2> /dev/null || echo unknown)}"
fact source.ref "${GITHUB_REF:-}"
fact source.event "${GITHUB_EVENT_NAME:-}"
fact source.run_id "${GITHUB_RUN_ID:-}"
fact source.run_attempt "${GITHUB_RUN_ATTEMPT:-}"
fact source.started "$STARTED"
fact job.arch "$(dpkg --print-architecture)"
fact job.storage "$STORAGE"
fact job.kind "$KIND"
fact_json job.tests "$(json_list "${TESTS[@]}")"
fact platform.kernel "$(uname -r)"
fact platform.os "$(. /etc/os-release && echo "$PRETTY_NAME")"
fact platform.cpu_model "$(LC_ALL=C lscpu | sed -n 's/^Model name: *//p' | head -n 1)"
fact_number platform.cpus "$n"
fact_number platform.memory_mib "$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)"
fact platform.cpus_peer "$PEER_CPUS"
fact platform.cpus_test "$TEST_CPUS"
fact platform.disk "$(findmnt -n -o SOURCE,FSTYPE -T "$WORK_DIR" | tr -s ' ')"
fact_number data.image_mib "$size_mib"
fact versions.ezio_fuse "$("$EZIO_FUSE_BIN" --version | awk '{print $NF}')"
EZIO_COMMIT=$(git -c safe.directory='*' -C "$EZIO_SRC" rev-parse HEAD)
fact versions.ezio "$EZIO_COMMIT"
fact versions.ezio_libtorrent "$(ldd "$EZIO_BIN" | awk '/libtorrent-rasterbar/ {print $1}')"
fact versions.libtorrent_2_0 "$(python3 -c 'import libtorrent; print(libtorrent.__version__)')"
fact versions.libtorrent_2_1 "$LT21_VERSION"
fact versions.qbittorrent "$(qbittorrent-nox --version 2>&1 | sed -n 1p | awk '{print $NF}')"
CONTAINER=$(python3 -c 'import json, sys
print(json.dumps({"image_id": sys.argv[1], "options": sys.argv[2:]}))' \
	"$(docker image inspect -f '{{.Id}}' "$LT21_IMAGE")" --network host "${LT21_OPTIONS[@]}")
for v in "${RESTORE[@]}"; do
	read -r client storage _ <<< "${SETUPS[$v]}"
	# client.py replaces it with the system that it sees.
	fact "setups.$v.environment.os" "$(. /etc/os-release && echo "$PRETTY_NAME")"
	[[ $client != libtorrent-2.1 ]] || fact_json "setups.$v.container" "$CONTAINER"
	fact "setups.$v.client" "$client"
	fact "setups.$v.storage" "$storage"
	fact "setups.$v.runs_in" "$([[ $client == libtorrent-2.1 ]] && echo container || echo host)"
done
# EZIO runs with its defaults, which its help shows.
fact_json setups.ezio.status "$("$EZIO_BIN" --help 2>&1 | python3 -c '
import json, re, sys
options = re.findall(r"--(\S+) arg \(=([^)]*)\)", sys.stdin.read())
print(json.dumps({"version": sys.argv[1][:12], "settings": dict(options)}))' "$EZIO_COMMIT")"
log "storage $STORAGE, $KIND extents, tests ${TESTS[*]}, image $size_mib MiB, $REPS repetitions, quick $QUICK"
cat "$FACTS"

# --- gRPC modules of EZIO for bt.py -----------------------------------------
mkdir -p "$FAST/py"
python3 -m grpc_tools.protoc -I "$EZIO_SRC" --python_out="$FAST/py" --grpc_python_out="$FAST/py" "$EZIO_SRC/ezio.proto"
export PYTHONPATH=$FAST/py

# --- Swarm: a dummy interface and opentracker, as transfer.sh does ---------
SWARM_IP=10.234.0.1
export SWARM_IP
TRACKER_PORT=6979
ip link add bench-ezio type dummy
UNDO+=("ip link del bench-ezio")
ip addr add "$SWARM_IP/32" dev bench-ezio
ip link set bench-ezio up

# --- Data -------------------------------------------------------------------
SRC_IMG=$FAST/src.img
INFO=$FAST/torrent.info
TORRENT=$FAST/sda1.torrent
python3 "$BENCH_DIR/data.py" image "$KIND" "$SIZE" "$SRC_IMG" "$INFO" 1 | tee "$LOG_DIR/data.txt"
python3 "$EZIO_SRC/utils/partclone_create_torrent.py" -p sda1 -c bench \
	-t "http://$SWARM_IP:$TRACKER_PORT/announce" -i "$INFO" -o "$TORRENT"
python3 "$E2E_DIR/verify.py" extents "$TORRENT" | tee -a "$LOG_DIR/data.txt"
BYTES=$(sed -n 's/^extents .*, bytes \([0-9]*\),.*/\1/p' "$LOG_DIR/data.txt")
fact_number data.bytes "$BYTES"
fact_number data.extents "$(grep -c '^offset: ' "$INFO")"
truncate -s "$SIZE" "$FAST/zero.img"
new_loop SRC_DEV "$SRC_IMG"
# The side under test seeds from its storage.
if [[ $STORAGE == disk ]]; then
	cp --sparse=always "$SRC_IMG" "$WORK_DIR/src.img"
	new_loop TEST_SRC_DEV "$WORK_DIR/src.img"
else
	TEST_SRC_DEV=$SRC_DEV
fi
# A plain ext4 with one file per extent, for a seeder without FUSE.
PLAIN_MIB=$((size_mib * 12 / 10 + 64))
if [[ " ${TESTS[*]} " == *" seed "* ]]; then
	truncate -s "${PLAIN_MIB}M" "$WORK_DIR/plain-src.img"
	new_loop PLAIN_SRC_DEV "$WORK_DIR/plain-src.img"
	mkfs.ext4 -F -q -E lazy_itable_init=0,lazy_journal_init=0 "$PLAIN_SRC_DEV"
	mkdir -p "$WORK_DIR/plainseed"
	mount "$PLAIN_SRC_DEV" "$WORK_DIR/plainseed"
	MOUNTS+=("$WORK_DIR/plainseed")
	mkdir -p "$WORK_DIR/plainseed/sda1"
	python3 "$BENCH_DIR/data.py" put "$INFO" "$SRC_IMG" "$WORK_DIR/plainseed/sda1"
	umount "$WORK_DIR/plainseed"
fi

INFO_HASH=$(python3 "$PY" info-hash "$TORRENT")
mkdir -p "$FAST/tracker" "$FAST/status"
echo "$INFO_HASH" > "$FAST/tracker/whitelist.txt"
chmod 755 "$FAST/tracker"
chmod 644 "$FAST/tracker/whitelist.txt"
opentracker -i "$SWARM_IP" -p "$TRACKER_PORT" -d "$FAST/tracker" -w /whitelist.txt \
	> "$LOG_DIR/tracker.log" 2>&1 &
PIDS+=("$!")
sleep 2
log "torrent $INFO_HASH, $BYTES bytes"

# --- Measurements -------------------------------------------------------------
# cpu PID: user + system seconds of a running process; empty without one.
cpu() {
	[[ -n $1 && -r /proc/$1/stat ]] || return 0
	awk -v t="$(getconf CLK_TCK)" '{sub(/.*\) /, ""); printf "%.2f", ($12 + $13) / t}' "/proc/$1/stat"
}
peak_kib() {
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

# --- The fixed peer: native EZIO on tmpfs ---------------------------------------
ezio_ready() {
	alive "$1" || die "EZIO $2 exited at start"
	python3 "$PY" ping ezio "$3" 2> /dev/null
}
# ezio_start VAR CPUS INDEX NAME: its gRPC is on port 15060+INDEX, below the
# range of ports that the kernel gives to outgoing connections.
ezio_start() {
	local var=$1 cpus=$2 idx=$3 name=$4
	taskset -c "$cpus" "$EZIO_BIN" --listen "127.0.0.1:$((15060 + idx))" --port "$((6890 + idx))" \
		--allow-multiple-connections-per-ip < /dev/null > "$LOG_DIR/$name.log" 2>&1 &
	PIDS+=("$!")
	printf -v "$var" '%s' "$!"
	wait_until 60 "EZIO $name gRPC" ezio_ready "$!" "$name" "127.0.0.1:$((15060 + idx))"
}
ezio_stop() {
	kill -TERM "$1"
	finewait "$1" 120 "EZIO"
}

# --- The client under test --------------------------------------------------------
# client_start sets CLIENT_PID, the client itself, and CLIENT_JOB, the child of
# this script. They differ only for a container.
CLIENT_COUNT=0
STATUS=$FAST/status/client.json
WEBUI=http://127.0.0.1:8182

# client_start SETUP TARGET: TARGET is the save path; EZIO gets its device
# with the torrent.
client_start() {
	local setup=$1 save=$2 client queue options=()
	read -r client _ queue <<< "${SETUPS[$setup]}"
	[[ $queue == - ]] || options=(--queue-bytes "$queue")
	rm -f "$STATUS"
	case $client in
	ezio)
		ezio_start CLIENT_JOB "$TEST_CPUS" 2 client-ezio
		;;
	libtorrent-2.0)
		taskset -c "$TEST_CPUS" python3 -u "$BENCH_DIR/client.py" "${options[@]}" \
			"$TORRENT" "$save" 6892 "$STATUS" < /dev/null > "$LOG_DIR/client-$setup.log" 2>&1 &
		CLIENT_JOB=$!
		PIDS+=("$!")
		;;
	libtorrent-2.1)
		CLIENT_COUNT=$((CLIENT_COUNT + 1))
		lt21_start "ezio-fuse-bench-$$-$CLIENT_COUNT" "$LOG_DIR/client-$setup.log" "$TORRENT" \
			"$FAST/status" "$save" "$BENCH_DIR/client.py" --disk-io pread \
			--min-version "$LT21_MIN_VERSION" "${options[@]}" "$TORRENT" "$save" 6892 "$STATUS"
		CLIENT_JOB=$LT21_DOCKER_PID
		POLL=0.05 lt21_wait_pid "ezio-fuse-bench-$$-$CLIENT_COUNT"
		CLIENT_PID=$LT21_PID
		return
		;;
	qbittorrent) qb_start "$save" ;;
	esac
	CLIENT_PID=$CLIENT_JOB
}

# client_wait SETUP SAVE_PATH [seed]: add the torrent, wait until the client has
# all of it, and print the time of the add and of the finish. The libtorrent
# client adds the torrent itself.
client_wait() {
	local setup=$1
	shift
	case $setup in
	ezio) python3 "$BENCH_DIR/wait.py" ezio 127.0.0.1:15062 1800 "$CLIENT_PID" "$TORRENT" "$@" ;;
	qbittorrent-*) python3 "$BENCH_DIR/wait.py" qb "$WEBUI" 1800 "$CLIENT_PID" "$TORRENT" "$@" ;;
	*) python3 "$BENCH_DIR/wait.py" lt "$STATUS" 1800 "$CLIENT_PID" ;;
	esac
}

# client_stop SETUP: return when the client itself has exited.
client_stop() {
	local end=$((SECONDS + 120))
	kill -TERM "$CLIENT_PID"
	if [[ $CLIENT_PID == "$CLIENT_JOB" ]]; then
		finewait "$CLIENT_PID" 120 "$1"
		CLIENT_RC=$EXIT_RC
	else
		# The entry goes away when every thread has ended. client_reap waits
		# for the container, so that its removal is not a part of the time.
		while [[ -e /proc/$CLIENT_PID ]]; do
			((SECONDS < end)) || die "$1 did not exit within 120 s"
			sleep 0.01
		done
	fi
}

# client_reap SETUP: wait for the container and check the exit code.
client_reap() {
	if [[ $CLIENT_PID != "$CLIENT_JOB" ]]; then
		finewait "$CLIENT_JOB" 60 "container of $1"
		CLIENT_RC=$EXIT_RC
	fi
	((CLIENT_RC == 0)) || log "$1 exited with $CLIENT_RC"
	[[ $1 != lt* ]] || ((CLIENT_RC == 0)) || die "$1 exited with $CLIENT_RC"
}

# client_mapped SETUP DIR: set MAPPED; the pread disk I/O must map no file.
client_mapped() {
	MAPPED=
	[[ $1 == lt* ]] || return 0
	MAPPED=no
	if grep -qF " $2/" "/proc/$CLIENT_PID/maps"; then
		MAPPED=yes
		[[ $1 != lt21-pread-* ]] || fail "$1 mapped a file of the torrent"
	fi
}

# The qBittorrent profile of transfer.sh: TCP only, no partial names. The WebUI
# shows a state that qBittorrent renews each 1500 ms by default. A renewal
# costs CPU time when the torrent has many files, so it is not below 250 ms.
qb_start() {
	local save=$1 dir=$FAST/qb extra=()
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
Session\RefreshInterval=250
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
	grep -q -- --confirm-legal-notice < <(qbittorrent-nox --help 2>&1) && extra=(--confirm-legal-notice)
	taskset -c "$TEST_CPUS" qbittorrent-nox --profile="$dir" "${extra[@]}" < /dev/null \
		> "$LOG_DIR/client-qbittorrent.log" 2>&1 &
	CLIENT_JOB=$!
	PIDS+=("$!")
	wait_until 60 "qBittorrent WebUI" python3 "$PY" ping qb "$WEBUI"
	# The status that client.py writes for libtorrent.
	python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import bt
def get(name):
    return json.loads(bt.http(sys.argv[2] + "/api/v2/app/" + name))
wanted = ("async_io_threads", "hashing_threads", "file_pool_size", "disk_queue_size", "disk_io_type",
          "disk_io_read_mode", "disk_io_write_mode", "checking_memory_use", "bittorrent_protocol",
          "refresh_interval")
prefs = get("preferences")
settings = {k: prefs[k] for k in wanted if k in prefs}
settings["libtorrent"] = get("buildInfo").get("libtorrent")
settings["finish_resolution_s"] = prefs["refresh_interval"] / 1000
version = bt.http(sys.argv[2] + "/api/v2/app/version").decode()
print(json.dumps({"version": version, "settings": settings}))' "$E2E_DIR" "$WEBUI" > "$STATUS"
}

# --- ezio-fuse --------------------------------------------------------------------
FUSE_PREFIX=(taskset -c "$TEST_CPUS")
# fuse_stop NAME: stop_fuse of lib.sh with finewait.
fuse_stop() {
	kill -TERM "${FUSE_PID[$1]}"
	finewait "${FUSE_PID[$1]}" 120 "ezio-fuse $1"
	((EXIT_RC == 0)) || die "ezio-fuse $1 exited with $EXIT_RC"
	! is_mounted "${FUSE_MNT[$1]}" || die "ezio-fuse $1 left its mount"
}
# fuse_count TEST SETUP: count the requests in the log of a --debug run.
fuse_count() {
	fact_json "fuse_requests.$1/$2" "$(python3 "$BENCH_DIR/fuselog.py" "$LOG_DIR/fuse-$1.log")"
	rm -f "$LOG_DIR/fuse-$1.log"
}

row() {
	local IFS=,
	echo "$*" >> "$CSV"
}

# --- Restore: the fixed seeder is native EZIO on the source in tmpfs --------
# restore_run SETUP REPETITION [debug]
restore_run() {
	local v=$1 rep=$2 debug=${3:-} dir=$WORK_DIR/r tgt=$WORK_DIR/tgt.img storage
	local tdev peer fuse='' called times t0 t1 t2 t3 c0 f0 p0 c1 f1 p1 parse='' check=ok flags=()
	read -r _ storage _ <<< "${SETUPS[$v]}"
	[[ -z $debug ]] || flags=(--debug)
	rm -rf "$dir" "$tgt"
	mkdir -p "$dir"
	if [[ $storage == directory ]]; then
		truncate -s "${PLAIN_MIB}M" "$tgt"
		new_loop tdev "$tgt"
		mkfs.ext4 -F -q -E lazy_itable_init=0,lazy_journal_init=0 "$tdev"
		mount -o noatime "$tdev" "$dir"
		MOUNTS+=("$dir")
	else
		truncate -s "$SIZE" "$tgt"
		new_loop tdev "$tgt"
	fi
	drop_caches
	ezio_start peer "$PEER_CPUS" 1 peer-seeder
	python3 "$BENCH_DIR/wait.py" ezio 127.0.0.1:15061 120 "$peer" "$TORRENT" "$SRC_DEV" seed > /dev/null
	if [[ $storage == ezio-fuse ]]; then
		start_fuse restore "$tdev" "$dir/sda1" --rw "${flags[@]}"
		fuse=${FUSE_PID[restore]}
	fi
	# The libtorrent client adds the torrent when it starts.
	p0=$(cpu "$peer") f0=$(cpu "$fuse")
	client_start "$v" "$dir"
	c0=$(cpu "$CLIENT_PID") called=$(now)
	if [[ $storage == device ]]; then
		times=$(client_wait "$v" "$tdev")
	else
		times=$(client_wait "$v" "$dir")
	fi
	read -r t0 t1 <<< "$times"
	local client_peak fuse_peak peer_peak
	c1=$(cpu "$CLIENT_PID") p1=$(cpu "$peer") f1=$(cpu "$fuse")
	client_peak=$(peak_kib "$CLIENT_PID") fuse_peak=$(peak_kib "$fuse") peer_peak=$(peak_kib "$peer")
	client_mapped "$v" "$dir"
	# Stop the client: it writes its queue and closes its files. Then make
	# the data durable.
	client_stop "$v"
	t2=$(now)
	case $storage in
	device) python3 -c 'import os, sys; fd = os.open(sys.argv[1], os.O_RDWR); os.fsync(fd)' "$tdev" ;;
	directory) sync -f "$dir" ;;
	ezio-fuse) fuse_stop restore ;;
	esac
	t3=$(now)
	client_reap "$v"
	ezio_stop "$peer"
	if [[ $v == lt* ]]; then
		times=$(python3 -c 'import json, sys
s = json.load(open(sys.argv[1]))
print("%.2f %.3f" % (s["cpu_at_add_s"], s["parse_s"]))' "$STATUS")
		read -r c0 parse <<< "$times"
	else
		log "restore $v repetition $rep: the helper needed $(sub "$t0" "$called") s before the add, not counted"
	fi
	[[ $v == ezio ]] || fact_json "setups.$v.status" "$(cat "$STATUS")"
	[[ -z $debug ]] || fuse_count restore "$v"
	drop_caches
	if [[ $storage == directory ]]; then
		python3 "$BENCH_DIR/data.py" check "$INFO" "$SRC_IMG" "$dir/sda1" > "$LOG_DIR/check.txt" 2>&1 || check=FAIL
		umount "$dir"
	else
		python3 "$E2E_DIR/verify.py" compare "$TORRENT" "$SRC_IMG" "$tdev" "$FAST/zero.img" > "$LOG_DIR/check.txt" 2>&1 || check=FAIL
	fi
	[[ $check == ok ]] || {
		cat "$LOG_DIR/check.txt"
		fail "restore $v repetition $rep: the target differs from the source"
	}
	losetup -d "$tdev"
	rm -f "$tgt"
	[[ -z $debug ]] || return 0
	row restore "$v" "$rep" "$BYTES" "$(sub "$t1" "$t0")" "$(sub "$t2" "$t1")" "$(sub "$t3" "$t2")" \
		"$(sub "$c1" "$c0")" "$client_peak" "$(sub "$f1" "$f0")" "$fuse_peak" "$(sub "$p1" "$p0")" "$peer_peak" \
		"$MAPPED" "$check" "$parse"
	log "restore $v repetition $rep: transfer $(sub "$t1" "$t0") s, stop $(sub "$t2" "$t1") s, sync $(sub "$t3" "$t2") s, check $check"
}

# --- Seed: the fixed leecher is native EZIO to a target in tmpfs ------------
# seed_run SETUP REPETITION [debug]
seed_run() {
	local v=$1 rep=$2 debug=${3:-} dir=$WORK_DIR/s tgt=$FAST/tgt.img storage
	local tdev peer fuse='' called times t0 t1 c0 f0 p0 c1 f1 p1 check=ok flags=()
	read -r _ storage _ <<< "${SETUPS[$v]}"
	[[ -z $debug ]] || flags=(--debug)
	rm -rf "$dir" "$tgt"
	mkdir -p "$dir"
	truncate -s "$SIZE" "$tgt"
	new_loop tdev "$tgt"
	case $storage in
	ezio-fuse)
		start_fuse seed "$TEST_SRC_DEV" "$dir/sda1" --ro "${flags[@]}"
		fuse=${FUSE_PID[seed]}
		;;
	directory)
		mount -o noatime "$PLAIN_SRC_DEV" "$dir"
		MOUNTS+=("$dir")
		;;
	esac
	client_start "$v" "$dir"
	client_wait "$v" "$TEST_SRC_DEV" seed > /dev/null
	# The seeder has checked its data; the transfer starts with cold caches.
	drop_caches
	ezio_start peer "$PEER_CPUS" 1 peer-leecher
	c0=$(cpu "$CLIENT_PID") p0=$(cpu "$peer") f0=$(cpu "$fuse") called=$(now)
	times=$(python3 "$BENCH_DIR/wait.py" ezio 127.0.0.1:15061 1800 "$peer" "$TORRENT" "$tdev")
	read -r t0 t1 <<< "$times"
	local client_peak fuse_peak peer_peak
	c1=$(cpu "$CLIENT_PID") p1=$(cpu "$peer") f1=$(cpu "$fuse")
	client_peak=$(peak_kib "$CLIENT_PID") fuse_peak=$(peak_kib "$fuse") peer_peak=$(peak_kib "$peer")
	client_mapped "$v" "$dir"
	ezio_stop "$peer"
	client_stop "$v"
	client_reap "$v"
	case $storage in
	ezio-fuse) fuse_stop seed ;;
	directory) umount "$dir" ;;
	esac
	[[ $v == ezio ]] || fact_json "setups.$v.status" "$(cat "$STATUS")"
	[[ -z $debug ]] || fuse_count seed "$v"
	python3 "$E2E_DIR/verify.py" compare "$TORRENT" "$SRC_IMG" "$tdev" "$FAST/zero.img" > "$LOG_DIR/check.txt" 2>&1 || check=FAIL
	[[ $check == ok ]] || {
		cat "$LOG_DIR/check.txt"
		fail "seed $v repetition $rep: the target of the fixed leecher differs"
	}
	losetup -d "$tdev"
	rm -f "$tgt"
	[[ -z $debug ]] || return 0
	row seed "$v" "$rep" "$BYTES" "$(sub "$t1" "$t0")" "" "" \
		"$(sub "$c1" "$c0")" "$client_peak" "$(sub "$f1" "$f0")" "$fuse_peak" "$(sub "$p1" "$p0")" "$peer_peak" \
		"$MAPPED" "$check" ""
	log "seed $v repetition $rep: transfer $(sub "$t1" "$t0") s, check $check;" \
		"the helper needed $(sub "$t0" "$called") s before the add, not counted"
}

# --- Runs -------------------------------------------------------------------
# order_index COUNT REPETITION PLACE: set INDEX to the setup at PLACE. The order
# is the zigzag 0, 1, -1, 2, -2, ... plus the repetition, modulo COUNT. With an
# even COUNT a setup has another setup before it in every repetition. For an
# odd one every second order is reversed, and only few pairs come back.
# Neighbors are balanced, places are not: with 5 repetitions the mean place in
# a restore, counted from 0 to 7, is 4.8 for ezio and 2.0 for lt21-pread-fuse-1m.
order_index() {
	local n=$1 rep=$2 i=$3
	((n % 2 == 0 || rep % 2)) || i=$((n - 1 - i))
	INDEX=$((((i % 2 ? (i + 1) / 2 : n - i / 2) + rep) % n))
}

for t in "${TESTS[@]}"; do
	if [[ $t == restore ]]; then list=("${RESTORE[@]}"); else list=("${SEED[@]}"); fi
	for ((rep = 1; rep <= REPS; rep++)); do
		for ((i = 0; i < ${#list[@]}; i++)); do
			order_index "${#list[@]}" "$rep" "$i"
			"${t}_run" "${list[INDEX]}" "$rep"
		done
	done
done
if ((DIAG)); then
	for t in "${TESTS[@]}"; do
		for v in "${DIAG_SETUPS[@]}"; do
			log "count the FUSE requests of $t $v with --debug, not timed"
			"${t}_run" "$v" 0 debug
		done
	done
fi
fact_number complete 1
report
cat "$LOG_DIR/summary.md"
