#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Restore test: an ext4 source on a loop device is captured as Clonezilla
# does (partclone torrent.info, then the EZIO torrent maker) and sent from a
# seeder to a leecher on 127.0.0.1 through a local opentracker.
#
# Usage: transfer.sh SEEDER LEECHER
#   SEEDER, LEECHER: libtorrent, transmission, qbittorrent, aria2, ezio or
#   libtorrent-2.1-BACKEND with the disk I/O BACKEND pread, mmap or posix.
#   libtorrent-2.1 runs in a container of LT21_IMAGE; ezio-fuse and every
#   other client run on the host.
#   A client other than ezio reads or writes the device through ezio-fuse,
#   read-only on the seeder and read-write on the leecher. EZIO uses the
#   device directly.
# Environment (see also lib.sh):
#   EZIO_SRC     checkout of tjjh89017/ezio (partclone_create_torrent.py,
#                ezio.proto); required
#   EZIO_BIN     ezio binary; required when a side is ezio
#   BLOCK_SIZE   ext4 block size of the source (default 4096); with 1024 the
#                source must have extents and gaps that do not fill a 4 KiB page
#   IMAGE_MIB    size of the source and target devices (default 1024)
#   TIMEOUT      seconds for the seeder check and for the download (default 900)
#   FILL_SEED    seed of the files of the source (default random)
#   LT21_IMAGE   image of tests/e2e/libtorrent, built before the test
#                (default ezio-fuse-e2e-libtorrent-2.1)
#   CLIENT_OPTION  --file-allocation of an aria2 leecher (default prealloc),
#                disk_write_mode of a libtorrent leecher (default: library),
#                part-files: a Transmission or qBittorrent leecher with
#                partial file names on must fail and change no byte, or
#                whole-disk: both sides are whole disks with a partition
#                table, and ezio-fuse serves the partition with --offset,
#                or utp: libtorrent and qBittorrent peers use only uTP;
#                the default is only TCP, as uTP can stall for 60 s
#
# The swarm stays on the runner: the torrent names only the local opentracker
# on a dummy interface (SWARM_IP), every client has DHT, PEX, LSD, UPnP and
# NAT-PMP off and binds to SWARM_IP where it can, and a sampler of `ss` fails
# the test on any client socket with a peer outside loopback and SWARM_IP.
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SEEDER=${1:?usage: transfer.sh SEEDER LEECHER}
LEECHER=${2:?usage: transfer.sh SEEDER LEECHER}
BLOCK_SIZE=${BLOCK_SIZE:-4096}
IMAGE_MIB=${IMAGE_MIB:-1024}
TIMEOUT=${TIMEOUT:-900}
CLIENT_OPTION=${CLIENT_OPTION:-}
LT21_IMAGE=${LT21_IMAGE:-ezio-fuse-e2e-libtorrent-2.1}
# Earlier 2.1 versions have bugs in the pread disk I/O.
LT21_MIN_VERSION=2.1.3
ARIA2_ALLOC=prealloc
LT_WRITE_MODE=
PART_FILES=0
WHOLE_DISK=0
PROTOCOL=tcp
# The partition of the whole-disk case starts at sector 2048, as fdisk does.
PART_START=$((2048 * 512))
if [[ $CLIENT_OPTION == whole-disk ]]; then
	[[ $SEEDER != ezio && $LEECHER != ezio ]] || die "whole-disk needs ezio-fuse on both sides"
	WHOLE_DISK=1
	CLIENT_OPTION=
fi
if [[ $CLIENT_OPTION == utp ]]; then
	for c in "$SEEDER" "$LEECHER"; do
		[[ $c == libtorrent* || $c == qbittorrent ]] || die "utp is for libtorrent and qBittorrent"
	done
	PROTOCOL=utp
	CLIENT_OPTION=
fi
if [[ $CLIENT_OPTION == part-files ]]; then
	[[ $LEECHER == transmission || $LEECHER == qbittorrent ]] ||
		die "part-files is for a Transmission or qBittorrent leecher"
	PART_FILES=1
	CLIENT_OPTION=
fi
case $LEECHER in
aria2) ARIA2_ALLOC=${CLIENT_OPTION:-prealloc} ;;
libtorrent) LT_WRITE_MODE=$CLIENT_OPTION ;;
*) [[ -z $CLIENT_OPTION ]] || die "CLIENT_OPTION is for an aria2 or libtorrent leecher" ;;
esac
EZIO_SRC=${EZIO_SRC:-}
EZIO_BIN=${EZIO_BIN:-}
# The partition name is the torrent name; the files are <name>/<hex offset>.
PART=sda1
TRACKER_PORT=6979
# The swarm address: a dummy interface with no link, so that no packet
# leaves the runner. Transmission 4 drops loopback peers that a tracker
# gives (is_martian_addr), so 127.0.0.1 cannot carry the swarm.
SWARM_IP=10.234.0.1
export SWARM_IP
TRACKER_URL="http://$SWARM_IP:$TRACKER_PORT/announce"
TORRENT=$WORK_DIR/$PART.torrent
CHECKSUMS=$WORK_DIR/checksums.txt
PY=$E2E_DIR/bt.py

exec > >(tee "$LOG_DIR/transfer.out") 2>&1
log "transfer test: seeder $SEEDER, leecher $LEECHER, ext4 block size $BLOCK_SIZE, peer protocol of libtorrent and qBittorrent: $PROTOCOL"

for c in "$SEEDER" "$LEECHER"; do
	case $c in
	libtorrent | transmission | qbittorrent | aria2 | ezio) ;;
	libtorrent-2.1-pread | libtorrent-2.1-mmap | libtorrent-2.1-posix) ;;
	*) die "unknown client: $c" ;;
	esac
done
[[ $BLOCK_SIZE == 1024 || $BLOCK_SIZE == 4096 ]] || die "BLOCK_SIZE must be 1024 or 4096"

need_root
need_cmd losetup mkfs.ext4 e2fsck partclone.ext4 opentracker python3 sha256sum mountpoint ss
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
[[ -f $EZIO_SRC/utils/partclone_create_torrent.py ]] ||
	die "EZIO_SRC must point to a checkout of tjjh89017/ezio"
python3 -c 'import libtorrent' || die "python3 libtorrent bindings are missing"

# --- Versions of the tools under test ---------------------------------------
{
	partclone.ext4 -v 2>&1 | head -n 2 || true
	python3 -c 'import libtorrent as lt; print("python3-libtorrent", lt.__version__)'
} | tee "$LOG_DIR/versions.txt"

if [[ $SEEDER == ezio || $LEECHER == ezio ]]; then
	[[ -x $EZIO_BIN ]] || die "EZIO_BIN must point to the ezio binary"
	python3 -c 'import grpc, grpc_tools' || die "python3 grpc and grpc_tools are missing"
	mkdir -p "$WORK_DIR/py"
	python3 -m grpc_tools.protoc -I "$EZIO_SRC" --python_out="$WORK_DIR/py" \
		--grpc_python_out="$WORK_DIR/py" "$EZIO_SRC/ezio.proto"
	export PYTHONPATH=$WORK_DIR/py
	echo "ezio commit $(git -C "$EZIO_SRC" rev-parse HEAD 2> /dev/null || echo unknown)" |
		tee -a "$LOG_DIR/versions.txt"
fi
if [[ $SEEDER == libtorrent-2.1-* || $LEECHER == libtorrent-2.1-* ]]; then
	need_cmd docker
	docker image inspect "$LT21_IMAGE" > /dev/null || die "no image $LT21_IMAGE: build tests/e2e/libtorrent"
	docker run --rm --pull=never "$LT21_IMAGE" \
		-c 'import libtorrent as lt; print("python3-libtorrent in the container", lt.__version__)' |
		tee -a "$LOG_DIR/versions.txt"
fi
if [[ $SEEDER == transmission || $LEECHER == transmission ]]; then
	need_cmd transmission-daemon
	transmission-daemon -V 2>&1 | sed -n 1p | tee -a "$LOG_DIR/versions.txt"
fi
if [[ $SEEDER == aria2 || $LEECHER == aria2 ]]; then
	need_cmd aria2c
	aria2c --version 2>&1 | sed -n 1p | tee -a "$LOG_DIR/versions.txt"
	log "aria2 leecher --file-allocation=$ARIA2_ALLOC"
fi
if [[ $SEEDER == qbittorrent || $LEECHER == qbittorrent ]]; then
	need_cmd qbittorrent-nox
	qbittorrent-nox --version 2>&1 | sed -n 1p | tee -a "$LOG_DIR/versions.txt"
fi

# --- 1. Source: ext4 with fragmented files, a checksum list -------------------
log "=== 1. source file system"
# whole_disk IMAGE VAR: a partition table with one partition of IMAGE_MIB
# at PART_START; VAR gets the whole disk, and ${VAR}_PART the partition.
whole_disk() {
	local img=$1 var=$2 disk part
	echo "start=$((PART_START / 512)), size=$((IMAGE_MIB * 2048)), type=83" |
		sfdisk -q "$img"
	new_loop disk "$img" -P
	part=${disk}p1
	wait_until 20 "partition $part" test -b "$part"
	printf -v "$var" '%s' "$disk"
	printf -v "${var}_PART" '%s' "$part"
	log "$img: disk $disk, partition $part at byte $PART_START"
}
FUSE_OFFSET=()
if ((WHOLE_DISK)); then
	need_cmd sfdisk
	truncate -s "$((IMAGE_MIB + 2))M" "$WORK_DIR/src.img"
	whole_disk "$WORK_DIR/src.img" SRC_DISK
	SRC_DEV=$SRC_DISK_PART
	FUSE_OFFSET=(--offset "$PART_START")
else
	truncate -s "${IMAGE_MIB}M" "$WORK_DIR/src.img"
	new_loop SRC_DEV "$WORK_DIR/src.img"
	SRC_DISK=$SRC_DEV
fi
mkfs.ext4 -F -q -b "$BLOCK_SIZE" -L e2e-src -E lazy_itable_init=0,lazy_journal_init=0 "$SRC_DEV"
mkdir -p "$WORK_DIR/srcmnt"
mount "$SRC_DEV" "$WORK_DIR/srcmnt"
MOUNTS+=("$WORK_DIR/srcmnt")
python3 "$E2E_DIR/fill.py" "$WORK_DIR/srcmnt" 300 150 3000 ${FILL_SEED:+"$FILL_SEED"} | tee "$LOG_DIR/fill.txt"
# Allocated ranges that are all zero: a client that skips zero blocks
# leaves the random target data there, and the compare finds it.
dd if=/dev/zero of="$WORK_DIR/srcmnt/zeros.bin" bs=1M count=32 conv=fsync status=none
(cd "$WORK_DIR/srcmnt" && find . -path ./lost+found -prune -o -type f -print0 |
	sort -z | xargs -0 sha256sum) > "$CHECKSUMS"
log "source: $(wc -l < "$CHECKSUMS") files, $(df -h --output=used "$WORK_DIR/srcmnt" | tail -n 1) used"
umount "$WORK_DIR/srcmnt"
e2fsck -fn "$SRC_DEV" > "$LOG_DIR/e2fsck-source.txt" 2>&1 ||
	die "the source file system is not clean"

# --- 2. Torrent as Clonezilla makes it -----------------------------------------
log "=== 2. torrent"
mkdir -p "$WORK_DIR/pc"
# The partclone command of Clonezilla ocs-gen-bt-metainfo, plus a log file.
partclone.ext4 -c -d -t -z 16777216 -L "$LOG_DIR/partclone.log" \
	-s "$SRC_DEV" -o "$WORK_DIR/pc" > "$LOG_DIR/partclone.out" 2>&1 ||
	die "partclone failed"
[[ -s $WORK_DIR/pc/torrent.info ]] || die "partclone wrote no torrent.info"
cp "$WORK_DIR/pc/torrent.info" "$LOG_DIR/torrent.info"
widths=$(awk '/^offset: / {print length($2)}' "$WORK_DIR/pc/torrent.info" | sort -u | paste -sd,)
log "partclone offset name width: $widths hex digits"
[[ $widths =~ ^[0-9]+$ ]] || die "the offset names of torrent.info differ in width: $widths"
python3 "$EZIO_SRC/utils/partclone_create_torrent.py" -p "$PART" -c ezio-fuse-e2e \
	-t "$TRACKER_URL" -i "$WORK_DIR/pc/torrent.info" -o "$TORRENT"
cp "$TORRENT" "$LOG_DIR/"
python3 "$PY" check-torrent "$TORRENT" "$TRACKER_URL"
subpage=()
[[ $BLOCK_SIZE == 1024 ]] && subpage=(--require-subpage)
python3 "$E2E_DIR/verify.py" extents "$TORRENT" "${subpage[@]}" | tee "$LOG_DIR/extents.txt"

INFO_HASH=$(python3 "$PY" info-hash "$TORRENT")
# Whitelist mode: opentracker accepts only the test info-hash. Started by
# root, opentracker chroots to -d and runs as nobody, so the whitelist path
# is inside that directory.
mkdir -p "$WORK_DIR/tracker"
echo "$INFO_HASH" > "$WORK_DIR/tracker/whitelist.txt"
chmod 755 "$WORK_DIR/tracker"
chmod 644 "$WORK_DIR/tracker/whitelist.txt"
ip link add ezio-e2e type dummy
UNDO+=("ip link del ezio-e2e")
ip addr add "$SWARM_IP/32" dev ezio-e2e
ip link set ezio-e2e up
ip -brief addr show ezio-e2e
opentracker -i "$SWARM_IP" -p "$TRACKER_PORT" -d "$WORK_DIR/tracker" -w /whitelist.txt \
	> "$LOG_DIR/tracker.log" 2>&1 &
TRACKER_PID=$!
PIDS+=("$TRACKER_PID")
tracker_up() {
	alive "$TRACKER_PID" || die "opentracker exited"
	(exec 3<> "/dev/tcp/$SWARM_IP/$TRACKER_PORT") 2> /dev/null
}
wait_until 20 "opentracker listens" tracker_up
sleep 1
! grep -q "Can't open accesslist" "$LOG_DIR/tracker.log" || die "opentracker cannot read the whitelist"
log "opentracker on $SWARM_IP:$TRACKER_PORT, info-hash $INFO_HASH"

# --- 3. Target: random bytes, so that a missing write shows -------------------
log "=== 3. target device"
if ((WHOLE_DISK)); then
	random_file "$WORK_DIR/tgt.img" "$((IMAGE_MIB + 2))"
	whole_disk "$WORK_DIR/tgt.img" TGT_DISK
	TGT_DEV=$TGT_DISK_PART
	# The bytes before the partition and the partition itself, before.
	dev_get "$TGT_DISK" 0 "$PART_START" > "$WORK_DIR/tgt.head"
	dev_get "$TGT_DEV" 0 "$((IMAGE_MIB * 1048576))" > "$WORK_DIR/tgt.before"
else
	random_file "$WORK_DIR/tgt.img" "$IMAGE_MIB"
	cp "$WORK_DIR/tgt.img" "$WORK_DIR/tgt.before"
fi
python3 "$E2E_DIR/verify.py" zeros "$TORRENT" "$SRC_DEV" "$WORK_DIR/tgt.before" $((32 * 1048576)) |
	tee "$LOG_DIR/zeros.txt"
((WHOLE_DISK)) || { new_loop TGT_DEV "$WORK_DIR/tgt.img"; TGT_DISK=$TGT_DEV; }
SRC_SHA=$(dev_sha "$SRC_DEV")
log "source $SRC_DEV sha256 $SRC_SHA, target $TGT_DEV"

# --- Clients -----------------------------------------------------------------
# CPID is a child of this script. MAIN_PID is the client process itself; it
# differs for a container, where CPID is the docker command.
declare -A CPID=() MAIN_PID=() CKIND=() CEND=() NWPID=()

# container_pid ROLE NAME: set MAIN_PID to the host pid of the container.
container_pid() {
	local pid
	alive "${CPID[$1]}" || die "the $1 container exited at start"
	pid=$(docker inspect -f '{{.State.Pid}}' "$2" 2> /dev/null) || return 1
	((pid > 0)) || return 1
	MAIN_PID[$1]=$pid
}

# show_container ROLE: where the client and its ezio-fuse run.
show_container() {
	local pid=${MAIN_PID[$1]} host client fuse
	host=$(readlink /proc/self/ns/mnt)
	client=$(readlink "/proc/$pid/ns/mnt")
	fuse=$(readlink "/proc/${FUSE_PID[$1]}/ns/mnt")
	[[ $client != "$host" ]] || die "the $1 client is not in a container"
	[[ $fuse == "$host" ]] || die "ezio-fuse of the $1 is not on the host"
	log "ok: the $1 client (pid $pid) is in a container ($client), its ezio-fuse on the host ($fuse)"
}

# mmap_watch ROLE PID DIR: record the first mapping of a file under DIR.
mmap_watch() {
	local role=$1 pid=$2 dir=$3
	while alive "$pid"; do
		if grep -F " $dir/" "/proc/$pid/maps" > "$LOG_DIR/mmap-$role.txt" 2> /dev/null; then
			return 0
		fi
		sleep 0.5
	done
	rm -f "$LOG_DIR/mmap-$role.txt"
}

# partial_names SEED: true for a leecher of the part-files case.
partial_names() {
	if [[ $1 != seed && $PART_FILES == 1 ]]; then echo true; else echo false; fi
}

write_transmission_conf() {
	local dir=$1 rpc=$2 port=$3 sp=$4 partial=${5:-false}
	mkdir -p "$dir"
	cat > "$dir/settings.json" << EOF
{
  "download-dir": "$sp",
  "bind-address-ipv4": "$SWARM_IP",
  "bind-address-ipv6": "::1",
  "incomplete-dir-enabled": false,
  "rename-partial-files": $partial,
  "torrent-added-verify-mode": "full",
  "preallocation": 0,
  "dht-enabled": false,
  "lpd-enabled": false,
  "pex-enabled": false,
  "port-forwarding-enabled": false,
  "peer-port": $port,
  "peer-port-random-on-start": false,
  "blocklist-enabled": false,
  "utp-enabled": false,
  "rpc-enabled": true,
  "rpc-port": $rpc,
  "rpc-bind-address": "127.0.0.1",
  "rpc-authentication-required": false,
  "rpc-whitelist-enabled": false,
  "rpc-host-whitelist-enabled": false,
  "start-added-torrents": true,
  "ratio-limit-enabled": false,
  "idle-seeding-limit-enabled": false,
  "download-queue-enabled": false,
  "seed-queue-enabled": false,
  "watch-dir-enabled": false,
  "message-level": 4
}
EOF
}

write_qbittorrent_conf() {
	local dir=$1 webui=$2 port=$3 sp=$4 partial=${5:-false}
	mkdir -p "$dir/qBittorrent/config"
	cat > "$dir/qBittorrent/config/qBittorrent.conf" << EOF
[LegalNotice]
Accepted=true

[BitTorrent]
Session\Port=$port
Session\BTProtocol=${PROTOCOL^^}
Session\UseRandomPort=false
Session\InterfaceAddress=$SWARM_IP
Session\IPFilteringEnabled=false
Session\AddTrackersEnabled=false
Session\AddTrackersFromURLEnabled=false
Session\DefaultSavePath=$sp
Session\TempPathEnabled=false
Session\AddExtensionToIncompleteFiles=$partial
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
WebUI\Port=$webui
WebUI\LocalHostAuth=false
WebUI\CSRFProtection=false
WebUI\HostHeaderValidation=false
WebUI\UseUPnP=false
Connection\UPnP=false
Connection\ResolvePeerCountries=false
General\UseRandomPort=false

[Network]
PortForwardingEnabled=false

[RSS]
AutoDownloader\EnableProcessing=false
Session\EnableProcessing=false
EOF
}

# start_client ROLE KIND INDEX TARGET: TARGET is the save path, or the
# device for ezio. INDEX picks the ports.
start_client() {
	local role=$1 kind=$2 idx=$3 target=$4 seed=$5
	local port=$((6890 + idx)) dir=$WORK_DIR/$role-$kind log=$LOG_DIR/client-$role.log pid container=
	mkdir -p "$dir"
	log "start $kind as $role (target $target)"
	case $kind in
	libtorrent)
		local mode=
		[[ $seed == seed ]] || mode=$LT_WRITE_MODE
		python3 -u "$PY" lt-run "$TORRENT" "$target" "$port" "$dir/status.json" "$mode" "$PROTOCOL" \
			< /dev/null > "$log" 2>&1 &
		pid=$!
		CKIND[$role]=lt
		CEND[$role]=$dir/status.json
		;;
	libtorrent-2.1-*)
		container=ezio-fuse-e2e-$role-$$
		UNDO+=("docker rm -f $container > /dev/null 2>&1")
		# The mount exists already, so the bind mount of its parent has it.
		# rslave: an unmount on the host reaches the container too. The paths
		# are those of the host, so that /proc/PID/maps shows them alike.
		docker run --rm --pull=never --name "$container" --network host -e SWARM_IP \
			--mount "type=bind,src=$PY,dst=/bt.py,readonly" \
			--mount "type=bind,src=$TORRENT,dst=$TORRENT,readonly" \
			--mount "type=bind,src=$dir,dst=$dir" \
			--mount "type=bind,src=$target,dst=$target,bind-propagation=rslave" \
			"$LT21_IMAGE" /bt.py lt-run "$TORRENT" "$target" "$port" "$dir/status.json" \
			"" "$PROTOCOL" "${kind#libtorrent-2.1-}" "$LT21_MIN_VERSION" \
			< /dev/null > "$log" 2>&1 &
		pid=$!
		CKIND[$role]=lt
		CEND[$role]=$dir/status.json
		;;
	transmission)
		local rpc=$((9190 + idx))
		# Its query of the global address (ip4/ip6.transmissionbt.com) goes
		# to a closed local port.
		if ! grep -q 'ip4.transmissionbt.com' /etc/hosts; then
			cp /etc/hosts "$WORK_DIR/hosts.orig"
			UNDO+=("cp '$WORK_DIR/hosts.orig' /etc/hosts")
			printf '127.0.0.1 ip4.transmissionbt.com\n::1 ip6.transmissionbt.com\n' >> /etc/hosts
		fi
		write_transmission_conf "$dir" "$rpc" "$port" "$target" "$(partial_names "$seed")"
		transmission-daemon -f -g "$dir" < /dev/null > "$log" 2>&1 &
		pid=$!
		CKIND[$role]="tr"
		CEND[$role]=http://127.0.0.1:$rpc/transmission/rpc
		;;
	qbittorrent)
		local webui=$((8180 + idx)) extra=()
		write_qbittorrent_conf "$dir" "$webui" "$port" "$target" "$(partial_names "$seed")"
		# qBittorrent 5 asks for this flag; version 4 reads the config key.
		if grep -q -- --confirm-legal-notice < <(qbittorrent-nox --help 2>&1); then
			extra=(--confirm-legal-notice)
		fi
		qbittorrent-nox --profile="$dir" "${extra[@]}" < /dev/null > "$log" 2>&1 &
		pid=$!
		CKIND[$role]=qb
		CEND[$role]=http://127.0.0.1:$webui
		;;
	aria2)
		local rpc=$((6800 + idx)) alloc=none
		# The seeder only reads; the leecher takes the mode under test.
		[[ $seed == seed ]] || alloc=$ARIA2_ALLOC
		# The seeder files exist with no control file: --check-integrity
		# makes aria2 hash them instead of refusing to start. The leecher
		# starts on an empty mount and needs no such option.
		# --seed-ratio=0.0: seed until stopped.
		local verify=()
		[[ $seed == seed ]] && verify=(--check-integrity=true)
		aria2c --enable-rpc --rpc-listen-port="$rpc" --rpc-listen-all=false \
			--dir="$target" --listen-port="$port" --interface="$SWARM_IP" --disable-ipv6=true \
			--enable-dht=false --enable-dht6=false --bt-enable-lpd=false \
			--enable-peer-exchange=false --bt-tracker-interval=5 \
			"${verify[@]}" --seed-ratio=0.0 --file-allocation="$alloc" \
			--console-log-level=notice --summary-interval=10 \
			--log="$dir/aria2.log" --log-level=info \
			"$TORRENT" < /dev/null > "$log" 2>&1 &
		pid=$!
		CKIND[$role]=a2
		CEND[$role]=http://127.0.0.1:$rpc/jsonrpc
		;;
	ezio)
		local addr=127.0.0.1:$((50060 + idx))
		"$EZIO_BIN" --listen "$addr" --port "$port" --allow-multiple-connections-per-ip \
			< /dev/null > "$log" 2>&1 &
		pid=$!
		CKIND[$role]=ezio
		CEND[$role]=$addr
		;;
	esac
	CPID[$role]=$pid
	MAIN_PID[$role]=$pid
	PIDS+=("$pid")
	if [[ -n $container ]]; then
		wait_until "$WAIT_TIMEOUT" "container of the $role" container_pid "$role" "$container"
		pid=${MAIN_PID[$role]}
		PIDS+=("$pid")
		show_container "$role"
	fi
	python3 -u "$PY" netwatch "$LOG_DIR/net-outside-$role.txt" "$pid" \
		> "$LOG_DIR/netwatch-$role.txt" 2>&1 &
	NWPID[$role]=$!
	PIDS+=("$!")
	if [[ $kind != ezio ]]; then
		mmap_watch "$role" "$pid" "$target" &
		PIDS+=("$!")
	fi
	if [[ ${CKIND[$role]} != lt ]]; then
		client_up() {
			alive "${CPID[$1]}" || die "$1 client exited at start"
			python3 "$PY" ping "${CKIND[$1]}" "${CEND[$1]}" > /dev/null 2>&1
		}
		wait_until "$WAIT_TIMEOUT" "$role $kind RPC" client_up "$role"
	fi
	case $kind in
	transmission)
		local v=()
		# Transmission checks the local data only on request.
		[[ $seed == seed ]] && v=(verify)
		python3 "$PY" tr-add "${CEND[$role]}" "$TORRENT" "$target" "${v[@]}"
		;;
	qbittorrent)
		python3 "$PY" qb-info "${CEND[$role]}" | tee -a "$LOG_DIR/versions.txt"
		python3 "$PY" qb-add "${CEND[$role]}" "$TORRENT" "$target"
		;;
	ezio)
		local s=()
		[[ $seed == seed ]] && s=(seed)
		python3 "$PY" ezio-add "${CEND[$role]}" "$TORRENT" "$target" "${s[@]}"
		;;
	esac
}

# wait_client ROLE [OTHER_ROLE]: wait for ROLE; an error of OTHER_ROLE
# ends the wait at once.
wait_client() {
	local role=$1 other=()
	[[ -n ${2:-} ]] && other=("${CKIND[$2]}" "${CEND[$2]}")
	python3 -u "$PY" wait "${CKIND[$role]}" "${CEND[$role]}" "$TIMEOUT" "$role" "${other[@]}" 2>&1 |
		tee "$LOG_DIR/wait-$role.txt"
}

stop_client() {
	local role=$1 lib
	kill -TERM "${NWPID[$role]}"
	wait_exit "${NWPID[$role]}" 30 "netwatch of the $role"
	cat "$LOG_DIR/netwatch-$role.txt"
	if [[ -s $LOG_DIR/net-outside-$role.txt ]]; then
		head -n 5 "$LOG_DIR/net-outside-$role.txt"
		die "the $role client had a socket with a peer outside loopback and $SWARM_IP"
	fi
	log "ok: the $role client used loopback and $SWARM_IP only"
	log "stop the $role client"
	if ! alive "${CPID[$role]}"; then
		log "the $role client has exited already"
		return 0
	fi
	if [[ ${MAIN_PID[$role]} != "${CPID[$role]}" ]]; then
		# This also shows that mmap_watch can read the maps of the container.
		lib=$(grep -m 1 -o '/[^ ]*libtorrent-rasterbar[^ ]*' "/proc/${MAIN_PID[$role]}/maps") ||
			die "no libtorrent library in the maps of the $role client"
		log "library of the $role client: $lib"
	fi
	if [[ ${CKIND[$role]} == ezio ]]; then
		python3 "$PY" ezio-shutdown "${CEND[$role]}"
	else
		kill -TERM "${MAIN_PID[$role]}"
	fi
	wait_exit "${CPID[$role]}" 120 "$role client"
	log "$role client exited with $EXIT_RC"
	if [[ ${CKIND[$role]} == lt ]]; then
		log "$role client: $(grep -m 1 '^libtorrent ' "$LOG_DIR/client-$role.log")"
	fi
}

# --- 4. Seeder ---------------------------------------------------------------
log "=== 4. seeder: $SEEDER"
if [[ $SEEDER == ezio ]]; then
	start_client seeder ezio 1 "$SRC_DEV" seed
else
	# Transmission and aria2 open the seed files O_RDWR and set the torrent
	# size; the read-only mount allows both and refuses every write.
	start_fuse seeder "$SRC_DISK" "$WORK_DIR/seed/$PART" --ro "${FUSE_OFFSET[@]}"
	start_client seeder "$SEEDER" 1 "$WORK_DIR/seed" seed
fi
wait_client seeder

# --- 5. Leecher --------------------------------------------------------------
log "=== 5. leecher: $LEECHER"
t0=$SECONDS
if [[ $LEECHER == ezio ]]; then
	start_client leecher ezio 2 "$TGT_DEV" leech
else
	start_fuse leecher "$TGT_DISK" "$WORK_DIR/leech/$PART" --rw "${FUSE_OFFSET[@]}"
	start_client leecher "$LEECHER" 2 "$WORK_DIR/leech" leech
fi
if ((PART_FILES)); then
	TIMEOUT=120
	if wait_client leecher seeder; then
		fail "the $LEECHER leecher completed with partial file names"
	elif ! alive "${CPID[leecher]}"; then
		rc=0
		wait "${CPID[leecher]}" 2> /dev/null || rc=$?
		log "ok: the $LEECHER leecher with partial file names exited with code $rc (no log line)"
	elif grep -q 'timeout after' "$LOG_DIR/wait-leecher.txt"; then
		fail "the $LEECHER leecher with partial file names reports no error"
	else
		log "ok: the $LEECHER leecher with partial file names stops with an error"
	fi
	grep -a 'create refused' "$LOG_DIR/fuse-leecher.log" | sed 's/\x1b\[[0-9;]*m//g' | head -n 3 || true
else
	wait_client leecher seeder
fi
log "download took $((SECONDS - t0)) s"
if [[ $LEECHER != ezio ]] && ((!PART_FILES)); then
	python3 "$E2E_DIR/verify.py" sizes "$TORRENT" "$WORK_DIR/leech/$PART" |
		tee -a "$LOG_DIR/extents.txt"
	log "files of the leecher ($LEECHER) beside the mount: $(find "$WORK_DIR/leech" -mindepth 1 -maxdepth 1 -printf "%f ")"
fi

# --- 6. Stop: clients first, then ezio-fuse by SIGTERM -------------------------
log "=== 6. stop"
stop_client leecher
stop_client seeder
[[ $LEECHER == ezio ]] || stop_fuse leecher TERM
[[ $SEEDER == ezio ]] || stop_fuse seeder TERM
for role in seeder leecher; do
	kind=$SEEDER
	[[ $role == leecher ]] && kind=$LEECHER
	[[ $kind == ezio ]] && continue
	if [[ -s $LOG_DIR/mmap-$role.txt ]]; then
		log "storage of the $role ($kind): mmap of files on the mount seen"
		head -n 3 "$LOG_DIR/mmap-$role.txt"
		[[ $kind != libtorrent-2.1-pread ]] || fail "the pread disk I/O of the $role mapped a file"
	else
		log "storage of the $role ($kind): no mmap of files on the mount seen (pread/pwrite)"
	fi
done

if ((PART_FILES)); then
	check_dev "$TGT_DEV" "$WORK_DIR/tgt.before" "partial file names: the target is unchanged"
	log "partial file name checks done"
	exit 0
fi

# --- 7. Verify ---------------------------------------------------------------
log "=== 7. verify"
python3 "$E2E_DIR/verify.py" compare "$TORRENT" "$SRC_DEV" "$TGT_DEV" "$WORK_DIR/tgt.before" |
	tee "$LOG_DIR/compare.txt"
[[ $(dev_sha "$SRC_DEV") == "$SRC_SHA" ]] || die "the seeder device changed"
if ((WHOLE_DISK)); then
	dev_get "$TGT_DISK" 0 "$PART_START" | cmp - "$WORK_DIR/tgt.head" ||
		fail "a byte before the partition of the target changed"
	log "ok: no byte before --offset changed on the target disk"
fi
log "ok: the seeder device did not change"
e2fsck -fn "$TGT_DEV" > "$LOG_DIR/e2fsck-target.txt" 2>&1 || {
	cat "$LOG_DIR/e2fsck-target.txt"
	die "e2fsck found errors on the target"
}
log "ok: e2fsck -fn of the target is clean"
mkdir -p "$WORK_DIR/tgtmnt"
mount -o ro "$TGT_DEV" "$WORK_DIR/tgtmnt"
MOUNTS+=("$WORK_DIR/tgtmnt")
(cd "$WORK_DIR/tgtmnt" && sha256sum --quiet --strict -c "$CHECKSUMS") ||
	die "checksums of the restored files differ"
log "ok: all $(wc -l < "$CHECKSUMS") files match their checksums"
umount "$WORK_DIR/tgtmnt"

log "transfer $SEEDER -> $LEECHER (block size $BLOCK_SIZE) passed"
