#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Stress job "Lifecycle": mount and unmount cycles under I/O. Each round
# mounts read-write or read-only, starts a client, and stops the daemon with
# SIGTERM, SIGINT or fusermount3 -u, while the client runs or after it was
# killed with SIGKILL. A busy mount stays served, so the stop is sent again
# when the client has ended. The daemon must exit with 0, and no mount,
# daemon or loop device may stay.
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=stress-lib.sh
source "$E2E_DIR/stress-lib.sh"
exec > >(tee "$LOG_DIR/stress-life.out") 2>&1

need_root
need_cmd losetup fusermount3 setsid python3
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
SIZE=$((64 * 1024 * 1024))
# The AppArmor profile of fusermount3 on Ubuntu allows an unmount only
# below $HOME, /mnt, /media, /run/user/UID and /tmp, not in WORK_DIR.
M=$(mktemp -d /tmp/ezio-fuse-life.XXXXXX)
UNDO+=("rmdir '$M'")
stress_begin lifecycle

gen 1 "$SIZE" "$WORK_DIR/dev.img"
new_loop DEV "$WORK_DIR/dev.img"
loops_before=$(losetup -l -n | wc -l)
mkdir -p "$M"

# reader MNT: read random names of a read-only mount until killed.
reader() {
	exec python3 -c 'import os, random, sys
rng = random.Random(int(sys.argv[2]))
while True:
    off = rng.randrange(0, int(sys.argv[3]))
    with open(os.path.join(sys.argv[1], "%x" % off), "rb") as f:
        f.read(rng.randrange(1, 1 << 20))' "$1" "$ROUND_SEED" "$SIZE"
}

# users: the processes with a file or a directory on the mount.
users() {
	local p f
	for p in /proc/[0-9]*; do
		for f in "$p"/cwd "$p"/fd/*; do
			if [[ $(readlink "$f" 2> /dev/null) == "$M"/* ]]; then
				echo "  ${p#/proc/} $(tr '\0' ' ' < "$p/cmdline" 2> /dev/null) -> $(readlink "$f")"
				break
			fi
		done
	done
}

# stop METHOD: one stop request.
stop() {
	case $1 in
	TERM | INT) kill "-$1" "$daemon" ;;
	fusermount)
		fusermount3 -u "$M" && return 0
		log "fusermount3 -u exits with $?; users of the mount:"
		users
		;;
	esac
}

while stress_next; do
	methods=(TERM INT fusermount)
	method=${methods[$((ROUND_SEED % 3))]}
	mode=$((ROUND_SEED / 3 % 3 == 0 ? 0 : 1)) # 0 read-only, 1 read-write
	kill_client=$((ROUND_SEED / 9 % 2))
	name=l$STRESS_ROUND
	if ((mode)); then
		# The model of the client starts from the device content.
		dd if="$DEV" of="$WORK_DIR/model.img" bs=1M status=none
		start_fuse "$name" "$DEV" "$M" --rw > /dev/null
		STRESS_DEVICE=$DEV setsid python3 "$E2E_DIR/stressfs.py" run "$M" "$WORK_DIR/model.img" "$SIZE" 0 \
			"$ROUND_SEED" 3 2 > "$WORK_DIR/client.txt" 2>&1 &
	else
		start_fuse "$name" "$DEV" "$M" --ro > /dev/null
		setsid bash -c "$(declare -f reader); ROUND_SEED=$ROUND_SEED SIZE=$SIZE reader '$M'" \
			> "$WORK_DIR/client.txt" 2>&1 &
	fi
	client=$!
	daemon=${FUSE_PID[$name]}
	log "mode $( ((mode)) && echo rw || echo ro), stop by $method, client $( ((kill_client)) && echo killed || echo running)"
	sleep "0.$((ROUND_SEED % 9 + 1))"
	if ((kill_client)); then
		kill -KILL -- "-$client" || log "no process group $client"
		sleep 0.2
		pgrep -a -g "$client" || true
	fi
	stop "$method"
	# The read-only client runs until killed; a read-write client ends in 3 s.
	if ! ((mode)); then
		sleep 0.5
		kill -KILL -- "-$client" 2> /dev/null || true
	fi
	rc=0
	wait "$client" || rc=$?
	# A client may fail only when the unmount came first.
	if ((mode && !kill_client && rc != 0)); then
		cat "$WORK_DIR/client.txt"
		is_mounted "$M" && stress_fail "the client exits with $rc on a mounted file system"
		log "the client stopped at the unmount"
	fi
	for _ in 1 2 3; do
		alive "$daemon" || break
		sleep 1
		alive "$daemon" || break
		log "the daemon still serves: stop again"
		stop "$method"
	done
	wait_exit "$daemon" "$WAIT_TIMEOUT" "ezio-fuse $name"
	((EXIT_RC == 0)) || stress_fail "ezio-fuse exits with $EXIT_RC after $method"
	! is_mounted "$M" || stress_fail "the mount stays after $method"
	! pgrep -f "^$EZIO_FUSE_BIN( |\$)" > /dev/null || stress_fail "an ezio-fuse process stays: $(pgrep -a -f "^$EZIO_FUSE_BIN")"
	[[ $(losetup -l -n | wc -l) == "$loops_before" ]] || stress_fail "the loop devices changed: $(losetup -l -n)"
	stress_count 1 0
	rm -f "$LOG_DIR/fuse-$name.log"
done
