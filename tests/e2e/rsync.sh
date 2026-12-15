#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# rsync with ezio-fuse. The source is a directory of regular files, one per
# extent, named by the hex offset and of the exact extent length. The
# destination is a read-write mount on a loop device with random data.
# After each case the caches are dropped and the whole device is compared
# with the reference.
#
# Environment (see also lib.sh):
#   SEED                  seed of all random data (default: random, printed)
#   RSYNC_SPARSE_EXPECT   --inplace --sparse over zero blocks: written, kept
#                         or detect (default kept: skipped blocks keep the old data)
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
exec > >(tee "$LOG_DIR/rsync.out") 2>&1

need_root
need_cmd rsync losetup cmp dd python3
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
SEED=${SEED:-$RANDOM$RANDOM}
RSYNC_SPARSE_EXPECT=${RSYNC_SPARSE_EXPECT:-kept}
export LC_ALL=C
log "seed $SEED (SEED=$SEED repeats this run)"
rsync --version | head -n 1
tool_versions

MIB=$((1024 * 1024))
FC=$E2E_DIR/filecheck.py
M=$WORK_DIR/mnt

# make_set NAME SIZE SEED: source image, extent list, a directory of
# extent files and the expected device content.
make_set() {
	local n=$1 size=$2 seed=$3 d=$WORK_DIR/$1
	mkdir -p "$d/src"
	python3 "$FC" plan "$seed" "$size" "$d/extents.txt" "$d/zeros.txt"
	gen "$seed" "$size" "$d/src.img"
	python3 "$FC" zero "$d/src.img" "$d/zeros.txt"
	gen "$((seed + 1))" "$size" "$d/before.img"
	cp "$d/before.img" "$d/expect.img"
	while read -r off len _; do
		dev_get "$d/src.img" "$off" "$len" > "$d/src/$(hx "$off")"
		ref_put "$d/expect.img" "$off" "$d/src/$(hx "$off")"
	done < "$d/extents.txt"
	# Every extent may meet the sparse logic of rsync.
	sed 's/ [a-z-]*$/ cp-sparse/' "$d/extents.txt" > "$d/extents-sparse.txt"
	cp "$d/before.img" "$d/dev.img"
	new_loop "DEVS[$n]" "$d/dev.img"
	log "set $n: $(wc -l < "$d/extents.txt") extent files, device $size bytes"
}

declare -A DEVS=()
make_set big $((64 * MIB)) "$SEED"
make_set small $((4 * MIB)) "$((SEED + 7))"
BIG=$WORK_DIR/big
SMALL=$WORK_DIR/small

# reset SET: write the random start content back to the device.
reset() {
	local d=$WORK_DIR/$1 dev=${DEVS[$1]}
	dd if="$d/before.img" of="$dev" bs=1M conv=fsync status=none
	check_dev "$dev" "$d/before.img" "reset of $1"
}

# sizes SET: each destination file has the length of its source file.
sizes() {
	local got
	while read -r off len _; do
		got=$(stat -c %s "$M/$(hx "$off")")
		[[ $got == "$len" ]] || fail "size of $(hx "$off") is $got, want $len"
	done < "$WORK_DIR/$1/extents.txt"
	log "ok: each destination file has the source length"
}

# expect_copy SET WHAT: device equals the expected content; on a
# difference the copy check names the extent.
expect_copy() {
	local d=$WORK_DIR/$1 dev=${DEVS[$1]}
	drop_caches
	if ! cmp -s "$dev" "$d/expect.img"; then
		python3 "$FC" compare-copy "$d/extents.txt" "$d/zeros.txt" "$d/src.img" "$dev" \
			"$d/before.img" written || true
		fail "$2: the device differs from the expected content"
	fi
	log "ok: $2 (device equals the expected content)"
}

# transferred LOG: the file count of rsync --stats.
transferred() {
	awk -F': ' '/Number of regular files transferred/ {gsub(/,/, "", $2); print $2}' "$1"
}

# --- 1. --inplace --whole-file ----------------------------------------------
log "=== 1. rsync -r --inplace --whole-file"
start_fuse r1 "${DEVS[big]}" "$M" --rw
rsync -r --inplace --whole-file "$BIG/src/" "$M/"
sizes big
stop_fuse r1 TERM
expect_copy big "rsync -r --inplace --whole-file"

# --- 2. -a, a second run, then --checksum ------------------------------------
log "=== 2. rsync -a"
reset big
start_fuse r2 "${DEVS[big]}" "$M" --rw
rsync -a --inplace --whole-file "$BIG/src/" "$M/"
sizes big
rsync -a --inplace --whole-file --stats "$BIG/src/" "$M/" > "$LOG_DIR/rsync-a-2.txt"
n=$(transferred "$LOG_DIR/rsync-a-2.txt")
total=$(wc -l < "$BIG/extents.txt")
log "second -a run transferred $n of $total files"
[[ $n == "$total" ]] || fail "second -a run: expected $total transfers (mtime is not stored), got $n"
rsync -a --inplace --whole-file --checksum --stats "$BIG/src/" "$M/" > "$LOG_DIR/rsync-a-checksum.txt"
n=$(transferred "$LOG_DIR/rsync-a-checksum.txt")
log "-a --checksum run transferred $n files"
[[ $n == 0 ]] || fail "-a --checksum run: expected no transfer, got $n"
stop_fuse r2 TERM
expect_copy big "rsync -a, again, and with --checksum"

# --- 3. Delta mode on a small device ---------------------------------------
log "=== 3. rsync --inplace --no-whole-file (small device)"
start_fuse r3 "${DEVS[small]}" "$M" --rw
# The first run creates the files; the second finds them and sends deltas.
for run in 1 2; do
	t0=$EPOCHREALTIME
	rsync -r --inplace --no-whole-file --stats "$SMALL/src/" "$M/" > "$LOG_DIR/rsync-delta-$run.txt"
	t1=$EPOCHREALTIME
	grep -E 'Number of regular files transferred|Literal data|Matched data|Total bytes' \
		"$LOG_DIR/rsync-delta-$run.txt"
	log "delta mode run $run took $(awk -v a="$t0" -v b="$t1" 'BEGIN {printf "%.1f", b - a}') s"
done
sizes small
stop_fuse r3 TERM
expect_copy small "rsync --inplace --no-whole-file"

# --- 4. Without --inplace: the temporary name is malformed ------------------
log "=== 4. rsync without --inplace"
reset big
start_fuse r4 "${DEVS[big]}" "$M" --rw
rc=0
rsync -r --whole-file "$BIG/src/" "$M/" > "$LOG_DIR/rsync-no-inplace.txt" 2>&1 || rc=$?
head -n 5 "$LOG_DIR/rsync-no-inplace.txt"
((rc != 0)) || fail "rsync without --inplace succeeded"
log "rsync without --inplace exits with $rc"
stop_fuse r4 TERM
check_dev "${DEVS[big]}" "$BIG/before.img" "rsync without --inplace leaves the device unchanged"

# --- 5. --inplace --sparse ---------------------------------------------------
log "=== 5. rsync --inplace --sparse"
start_fuse r5 "${DEVS[big]}" "$M" --rw
rc=0
rsync -r --inplace --sparse --whole-file "$BIG/src/" "$M/" > "$LOG_DIR/rsync-sparse.txt" 2>&1 || rc=$?
head -n 5 "$LOG_DIR/rsync-sparse.txt"
((rc == 0)) || fail "rsync --inplace --sparse exits with $rc"
stop_fuse r5 TERM
drop_caches
python3 "$FC" compare-copy "$BIG/extents-sparse.txt" "$BIG/zeros.txt" "$BIG/src.img" "${DEVS[big]}" \
	"$BIG/before.img" "$RSYNC_SPARSE_EXPECT" | tee "$LOG_DIR/rsync-sparse-check.txt"

# --- 6. --delete -------------------------------------------------------------
log "=== 6. rsync --delete"
reset big
start_fuse r6 "${DEVS[big]}" "$M" --rw
# An extra name past the last extent; --delete unlinks it, the disk stays.
truncate -s 4096 "$M/3fff000"
rsync -r --inplace --whole-file --delete -i "$BIG/src/" "$M/" > "$LOG_DIR/rsync-delete.txt"
grep '^\*deleting' "$LOG_DIR/rsync-delete.txt" || true
grep -qx '\*deleting *3fff000' "$LOG_DIR/rsync-delete.txt" || fail "rsync --delete did not delete the extra name"
[[ $(grep -c '^\*deleting' "$LOG_DIR/rsync-delete.txt") == 1 ]] || fail "rsync --delete deleted other names"
[[ ! -e $M/3fff000 ]] || fail "the extra name stays after --delete"
log "ok: rsync --delete removes only the extra name"
stop_fuse r6 TERM
expect_copy big "rsync --delete"

# --- 7. The mount as the source ----------------------------------------------
log "=== 7. the mount as the source"
start_fuse r7ro "${DEVS[big]}" "$M" --ro
mkdir -p "$WORK_DIR/out-ro" "$WORK_DIR/out-r" "$WORK_DIR/out-list"
rsync -r "$M/" "$WORK_DIR/out-ro/"
[[ -z $(ls -A "$WORK_DIR/out-ro") ]] || fail "a recursive copy from the read-only mount copied files"
log "ok: a recursive copy from the read-only mount copies no file (readdir is empty)"
stop_fuse r7ro TERM
start_fuse r7 "${DEVS[big]}" "$M" --rw
while read -r off len _; do
	truncate -s "$len" "$M/$(hx "$off")"
	hx "$off"
	echo
done < "$BIG/extents.txt" > "$WORK_DIR/names.txt"
rsync --files-from="$WORK_DIR/names.txt" "$M/" "$WORK_DIR/out-list/"
rsync -r "$M/" "$WORK_DIR/out-r/"
for f in "$BIG/src"/*; do
	cmp "$f" "$WORK_DIR/out-list/${f##*/}" || fail "--files-from copy of ${f##*/} from the mount"
	cmp "$f" "$WORK_DIR/out-r/${f##*/}" || fail "recursive copy of ${f##*/} from the mount"
done
log "ok: --files-from and a recursive copy give each created name with its length"
stop_fuse r7 TERM
expect_copy big "the mount as the source changes nothing"

# --- 8. rsync daemon on 127.0.0.1 -----------------------------------------
log "=== 8. rsync daemon"
reset big
start_fuse r8 "${DEVS[big]}" "$M" --rw
cat > "$WORK_DIR/rsyncd.conf" << EOF
use chroot = no
uid = root
gid = root
[dst]
path = $M
read only = false
EOF
rsync --daemon --no-detach --address=127.0.0.1 --port=8730 --config="$WORK_DIR/rsyncd.conf" \
	--log-file="$LOG_DIR/rsyncd.log" &
PIDS+=("$!")
DAEMON=$!
daemon_up() {
	alive "$DAEMON" || fail "rsync daemon exited"
	(exec 3<> /dev/tcp/127.0.0.1/8730) 2> /dev/null
}
wait_until 20 "rsync daemon" daemon_up
rsync -r --inplace --whole-file "$BIG/src/" rsync://127.0.0.1:8730/dst/
kill -TERM "$DAEMON"
wait_exit "$DAEMON" 30 "rsync daemon"
stop_fuse r8 TERM
expect_copy big "rsync over the daemon protocol"

log "all rsync checks passed"
