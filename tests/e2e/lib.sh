# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=bash
# Shared helpers of the end-to-end tests. Source this file, do not run it.
#
# Environment:
#   EZIO_FUSE_BIN  ezio-fuse binary (default: ./ezio-fuse of the repository)
#   LOG_DIR        logs, kept after the run (default: ./e2e-logs)
#   WORK_DIR       images and mount points (default: new dir under /var/tmp)
#   KEEP_WORK=1    keep WORK_DIR after the run

E2E_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$E2E_DIR/../.." && pwd)
EZIO_FUSE_BIN=$(realpath "${EZIO_FUSE_BIN:-$REPO/ezio-fuse}")
LOG_DIR=${LOG_DIR:-$PWD/e2e-logs}
mkdir -p "$LOG_DIR"
LOG_DIR=$(cd "$LOG_DIR" && pwd)
WORK_DIR=${WORK_DIR:-$(mktemp -d /var/tmp/ezio-fuse-e2e.XXXXXX)}
mkdir -p "$WORK_DIR"
# Seconds to wait for a mount, a start or a stop.
WAIT_TIMEOUT=${WAIT_TIMEOUT:-60}

LOOPS=()
MOUNTS=()
PIDS=()
# Commands that undo a change of the system, run by cleanup in order.
UNDO=()
# Command words put before ezio-fuse, for example to run it as another user.
FUSE_PREFIX=()
declare -A FUSE_PID=()
declare -A FUSE_MNT=()

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() {
	log "FAIL: $*"
	exit 1
}

# fail MSG: record a failed check and go on. The script exits with 1 at the
# end and lists every failure. die is for a broken state only.
FAILURES=()
fail() {
	log "FAIL: $*"
	FAILURES+=("$*")
}

need_root() {
	[[ $(id -u) == 0 ]] || die "run as root: loop devices and mounts need it"
}

need_cmd() {
	local c
	for c in "$@"; do
		command -v "$c" > /dev/null || die "missing command: $c"
	done
}

# alive PID: true while the process runs (a zombie counts as ended).
alive() {
	local st
	st=$(sed 's/.*) //' "/proc/$1/stat" 2> /dev/null) || return 1
	[[ ${st%% *} != Z ]]
}

# wait_until TIMEOUT DESCRIPTION COMMAND...: poll COMMAND every POLL
# seconds (default 0.5).
wait_until() {
	local t=$1 desc=$2
	shift 2
	local end=$((SECONDS + t))
	until "$@"; do
		((SECONDS < end)) || die "timeout after $t s: $desc"
		sleep "${POLL:-0.5}"
	done
}

# wait_exit PID TIMEOUT DESCRIPTION: wait for a child, set EXIT_RC.
wait_exit() {
	local pid=$1 t=$2 desc=$3
	local end=$((SECONDS + t))
	while alive "$pid"; do
		((SECONDS < end)) || die "$desc did not exit within $t s"
		sleep 0.5
	done
	EXIT_RC=0
	wait "$pid" || EXIT_RC=$?
}

# new_loop VAR FILE [LOSETUP_OPTION...]: attach FILE to a free loop device
# and store the device in VAR. No command substitution, so that cleanup
# sees the device.
new_loop() {
	local dev var=$1 file=$2
	shift 2
	dev=$(losetup --find --show "$@" "$file") || die "losetup failed for $file"
	LOOPS+=("$dev")
	printf -v "$var" '%s' "$dev"
}

# random_file PATH MIB: a file of random bytes.
random_file() {
	head -c "$(($2 * 1024 * 1024))" /dev/urandom > "$1"
	[[ $(stat -c %s "$1") == $(($2 * 1024 * 1024)) ]] || die "short random file $1"
}

dev_sha() { sha256sum "$1" | awk '{print $1}'; }

hx() { printf '%x' "$1"; }

# gen SEED LENGTH OUT: random bytes from a fixed seed.
gen() { python3 "$E2E_DIR/filecheck.py" gen "$1" "$2" > "$3"; }

drop_caches() {
	sync
	echo 3 > /proc/sys/vm/drop_caches
}

# ref_put REF OFFSET FILE: the change of a test applied to the reference.
# The helpers use Python, so that a tool under test (dd of BusyBox, for
# example) does not check itself.
ref_put() { python3 "$E2E_DIR/filecheck.py" put "$1" "$2" "$3"; }

# dev_get DEV OFFSET LENGTH: bytes read from the device itself.
dev_get() { python3 "$E2E_DIR/filecheck.py" get "$1" "$2" "$3"; }

# make_data NAME SIZE SEED: in WORK_DIR/NAME, a source image, an extent
# list, a directory of extent files, the start content (before.img) and the
# expected device content after a copy of all extents (expect.img).
make_data() {
	local size=$2 seed=$3 d=$WORK_DIR/$1
	rm -rf "$d/src"
	mkdir -p "$d/src"
	python3 "$E2E_DIR/filecheck.py" plan "$seed" "$size" "$d/extents.txt" "$d/zeros.txt"
	gen "$seed" "$size" "$d/src.img"
	python3 "$E2E_DIR/filecheck.py" zero "$d/src.img" "$d/zeros.txt"
	gen "$((seed + 1))" "$size" "$d/before.img"
	cp "$d/before.img" "$d/expect.img"
	while read -r off len _; do
		dev_get "$d/src.img" "$off" "$len" > "$d/src/$(hx "$off")"
		ref_put "$d/expect.img" "$off" "$d/src/$(hx "$off")"
	done < "$d/extents.txt"
	# Every extent may meet the sparse logic of rsync.
	sed 's/ [a-z-]*$/ cp-sparse/' "$d/extents.txt" > "$d/extents-sparse.txt"
}

# make_set NAME SIZE SEED: make_data, and a loop device on a copy of
# before.img in DEVS[NAME].
make_set() {
	local n=$1 size=$2 d=$WORK_DIR/$1
	make_data "$@"
	cp "$d/before.img" "$d/dev.img"
	new_loop "DEVS[$n]" "$d/dev.img"
	log "set $n: $(wc -l < "$d/extents.txt") extent files, device $size bytes"
}

# is_mounted DIR: DIR is a mount point. It reads the mount table, because
# root cannot stat a FUSE mount of another user without allow_other.
is_mounted() {
	awk -v d="${1%/}" '$5 == d {found = 1} END {exit !found}' /proc/self/mountinfo
}

# has_option TOOL OPTION CMD...: CMD probes OPTION of TOOL in a scratch
# directory. A missing option is a skip, written to skips.txt; a check that
# fails is never a skip.
has_option() {
	local tool=$1 opt=$2 dir
	shift 2
	dir=$(mktemp -d "$WORK_DIR/probe.XXXXXX")
	printf 'probe\n' > "$dir/in"
	if (cd "$dir" && "$@") > "$dir/out" 2>&1; then
		rm -rf "$dir"
		return 0
	fi
	log "SKIP: $tool has no $opt ($(head -n 1 "$dir/out"))"
	echo "$tool has no $opt" >> "$LOG_DIR/skips.txt"
	rm -rf "$dir"
	return 1
}

# tool_versions: the tools under test and the C library.
tool_versions() {
	local f
	log "cp: $(cp --version 2>&1 | sed -n 1p)"
	f=$(readlink -f "$(command -v cp)")
	log "cp is $f"
	log "libc: $( (ldd --version 2>&1 || true) | head -n 1)"
	[[ -r /etc/os-release ]] && log "os: $(. /etc/os-release && echo "$PRETTY_NAME")"
	return 0
}

# check_dev DEV REF WHAT: drop the caches and compare the whole device.
check_dev() {
	drop_caches
	if ! cmp "$1" "$2" > "$LOG_DIR/cmp.txt" 2>&1; then
		cat "$LOG_DIR/cmp.txt"
		cmp -l "$1" "$2" 2> /dev/null | head -n 5 || true
		fail "after $3: the device differs from the reference"
		# The next checks compare against the present device content.
		dd if="$1" of="$2" bs=1M status=none
		return
	fi
	log "ok: $3 (device equals the reference)"
}

# expect_fail MESSAGE DESCRIPTION COMMAND...: the command must fail and
# print MESSAGE.
# expect_fail ERRNO_NAME DESC CMD...: CMD must fail. Messages of GNU and
# uutils tools differ, so only the exit code counts; fsops.py checks errno.
expect_fail() {
	local want=$1 desc=$2 out rc=0
	shift 2
	out=$(LC_ALL=C "$@" 2>&1) || rc=$?
	if ((rc == 0)); then
		fail "$desc: succeeded, expected $want"
		return
	fi
	log "ok: $desc fails with exit code $rc (expected $want): ${out%%$'\n'*}"
}

fuse_ready() {
	local name=$1
	alive "${FUSE_PID[$name]}" || die "ezio-fuse $name exited before it was mounted"
	# The log can hold ANSI colors, as in "ESC[1mmounted"; drop them first.
	grep -qw mounted < <(sed 's/\x1b\[[0-9;]*m//g' "$LOG_DIR/fuse-$name.log") &&
		is_mounted "${FUSE_MNT[$name]}"
}

# start_fuse NAME DEVICE MOUNTPOINT [FLAG...]: start ezio-fuse in the
# background and wait for its "mounted" log line and the mount.
start_fuse() {
	local name=$1 dev=$2 mnt=$3
	shift 3
	start_fuse_args "$name" "$mnt" --device "$dev" "$@" "$mnt"
}

# start_fuse_args NAME MOUNTPOINT ARG...: the same with the whole command line.
start_fuse_args() {
	local name=$1 mnt=$2
	shift 2
	mkdir -p "$mnt"
	log "start ezio-fuse $name: $*"
	# A background job of a script starts with SIGINT ignored, and ezio-fuse
	# keeps an ignored signal ignored. The shim restores the default.
	python3 -c 'import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_DFL)
os.execvp(sys.argv[1], sys.argv[1:])' "${FUSE_PREFIX[@]}" "$EZIO_FUSE_BIN" "$@" \
		< /dev/null > "$LOG_DIR/fuse-$name.log" 2>&1 &
	FUSE_PID[$name]=$!
	FUSE_MNT[$name]=$mnt
	PIDS+=("$!")
	MOUNTS+=("$mnt")
	wait_until "$WAIT_TIMEOUT" "ezio-fuse $name mount" fuse_ready "$name"
	log "ezio-fuse $name mounted (pid ${FUSE_PID[$name]})"
}

# stop_fuse NAME [SIGNAL]: signal ezio-fuse and require exit code 0 and
# no mount left.
stop_fuse() {
	local name=$1 sig=${2:-TERM}
	log "stop ezio-fuse $name with SIG$sig"
	kill "-$sig" "${FUSE_PID[$name]}"
	wait_exit "${FUSE_PID[$name]}" "$WAIT_TIMEOUT" "ezio-fuse $name"
	((EXIT_RC == 0)) || die "ezio-fuse $name exited with $EXIT_RC after SIG$sig"
	! is_mounted "${FUSE_MNT[$name]}" || die "ezio-fuse $name left its mount"
	log "ezio-fuse $name exited with 0"
}

dump_logs() {
	local f
	for f in "$LOG_DIR"/*.log; do
		[[ -f $f ]] || continue
		echo "===== $f (last 100 lines)"
		tail -n 100 "$f"
	done
}

cleanup() {
	local rc=$? i pid
	set +e
	if ((${#FAILURES[@]})); then
		log "${#FAILURES[@]} check(s) failed:"
		printf '  FAIL: %s\n' "${FAILURES[@]}"
		((rc != 0)) || rc=1
	fi
	exec 9<&- 2> /dev/null
	for pid in "${PIDS[@]}"; do
		kill -TERM "$pid" 2> /dev/null
	done
	for pid in "${PIDS[@]}"; do
		for _ in $(seq 20); do
			alive "$pid" || break
			sleep 0.5
		done
		kill -KILL "$pid" 2> /dev/null
	done
	for ((i = ${#MOUNTS[@]} - 1; i >= 0; i--)); do
		if is_mounted "${MOUNTS[$i]}"; then
			umount "${MOUNTS[$i]}" 2> /dev/null || umount -l "${MOUNTS[$i]}"
		fi
	done
	for pid in "${PIDS[@]}"; do
		wait "$pid" 2> /dev/null
	done
	for ((i = ${#LOOPS[@]} - 1; i >= 0; i--)); do
		losetup -d "${LOOPS[$i]}" 2> /dev/null
	done
	for i in "${UNDO[@]}"; do
		eval "$i"
	done
	if ((rc != 0)); then
		dump_logs
		log "FAILED with exit code $rc; logs are in $LOG_DIR"
	fi
	if [[ ${KEEP_WORK:-0} != 1 ]]; then
		rm -rf "$WORK_DIR"
	fi
	exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
