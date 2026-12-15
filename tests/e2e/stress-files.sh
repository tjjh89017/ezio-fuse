#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Stress job "Files": each round writes random data to a loop device, mounts
# it read-write (with or without --offset), and runs stressfs.py with several
# workers. After the unmount stressfs.py checks the whole device, gaps
# included, against its model.
#
# Environment (see also lib.sh and stress-lib.sh):
#   ROUND_SECONDS  run time of one mount (default: a quarter of MINUTES,
#                  from 60 to 600 s)
#   WORKERS        processes on the mount at the same time (default 4)
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=stress-lib.sh
source "$E2E_DIR/stress-lib.sh"
exec > >(tee "$LOG_DIR/stress-files.out") 2>&1

need_root
need_cmd losetup cmp dd python3
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
ROUND_SECONDS=${ROUND_SECONDS:-$((MINUTES * 15 < 60 ? 60 : MINUTES * 15 > 600 ? 600 : MINUTES * 15))}
WORKERS=${WORKERS:-4}
SIZE=$((64 * 1024 * 1024))
M=$WORK_DIR/mnt
stress_begin files
log "rounds of $ROUND_SECONDS s with $WORKERS workers"

truncate -s "$SIZE" "$WORK_DIR/dev.img"
new_loop DEV "$WORK_DIR/dev.img"
while stress_next; do
	gen "$ROUND_SEED" "$SIZE" "$WORK_DIR/expect.img"
	dd if="$WORK_DIR/expect.img" of="$DEV" bs=1M conv=fsync status=none
	# Offsets on the sector grids and off them.
	offsets=(0 0 512 4096 12345 $((1024 * 1024 + 1)))
	offset=${offsets[$((ROUND_SEED % ${#offsets[@]}))]}
	args=(--rw)
	((offset == 0)) || args+=(--offset "$offset")
	start_fuse "f$STRESS_ROUND" "$DEV" "$M" "${args[@]}"
	log "--offset $offset"
	rc=0
	rm -f "$LOG_DIR/history.txt" "$WORK_DIR/mask.img"
	truncate -s "$SIZE" "$WORK_DIR/mask.img"
	STRESS_DEVICE=$DEV STRESS_HISTORY=$LOG_DIR/history.txt STRESS_MASK=$WORK_DIR/mask.img \
		python3 "$E2E_DIR/stressfs.py" run "$M" "$WORK_DIR/expect.img" $((SIZE - offset)) "$offset" \
		"$ROUND_SEED" "$ROUND_SECONDS" "$WORKERS" | tee "$WORK_DIR/round.txt" || rc=$?
	read -r _ ops _ bytes _ < <(grep '^ops ' "$WORK_DIR/round.txt" || echo "ops 0 bytes 0")
	stress_count "$ops" "$bytes"
	((rc == 0)) || stress_fail "stressfs.py exits with $rc"
	stop_fuse "f$STRESS_ROUND" TERM
	python3 "$E2E_DIR/stressfs.py" check "$WORK_DIR/expect.img" "$WORK_DIR/mask.img" "$DEV" \
		$((SIZE - offset)) "$offset" "$ROUND_SEED" "$WORKERS" "$LOG_DIR/history.txt" ||
		stress_fail "the device differs from the model after the unmount"
	# The history of every operation is kept for a failed round only.
	rm -f "$LOG_DIR/history.txt"
	rm -f "$LOG_DIR/fuse-f$STRESS_ROUND.log"
done
