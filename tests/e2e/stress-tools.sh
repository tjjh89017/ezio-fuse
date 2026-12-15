#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Stress job "Tools": each round makes new random extents (filecheck.py plan)
# and a new start content, then on a new read-write mount:
#   1. creates every extent with truncate and copies it out with rsync
#      --files-from and rsync -r (the old disk data, as rsync.sh section 7),
#   2. writes every extent with cp or dd,
#   3. reads every extent back with rsync, cp and dd,
# and after the unmount compares the whole device.
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=stress-lib.sh
source "$E2E_DIR/stress-lib.sh"
exec > >(tee "$LOG_DIR/stress-tools.out") 2>&1

need_root
need_cmd rsync losetup cmp dd cp python3
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
export LC_ALL=C
SIZE=$((64 * 1024 * 1024))
M=$WORK_DIR/mnt
D=$WORK_DIR/set
stress_begin tools
rsync --version | sed -n 1p
tool_versions

truncate -s "$SIZE" "$WORK_DIR/dev.img"
new_loop DEV "$WORK_DIR/dev.img"

# same SRC COPY WHAT: COPY equals SRC; else stop with the sizes.
same() {
	cmp -s "$1" "$2" && return 0
	stress_fail "$3: $(stat -c %s "$2" 2> /dev/null || echo missing) bytes, want $(stat -c %s "$1"); size on the mount $(stat -c %s "$M/${1##*/}")"
}

while stress_next; do
	make_data set "$SIZE" "$ROUND_SEED" > /dev/null
	dd if="$D/before.img" of="$DEV" bs=1M conv=fsync status=none
	start_fuse "t$STRESS_ROUND" "$DEV" "$M" --rw > /dev/null
	rm -rf "$WORK_DIR/out" "$WORK_DIR/old"
	mkdir -p "$WORK_DIR/out"/{list,r,cp,dd} "$WORK_DIR/old"
	n=0
	bytes=0
	while read -r off len _; do
		name=$(hx "$off")
		truncate -s "$len" "$M/$name"
		dev_get "$D/before.img" "$off" "$len" > "$WORK_DIR/old/$name"
		echo "$name"
		n=$((n + 1))
		bytes=$((bytes + len))
	done < "$D/extents.txt" > "$WORK_DIR/names.txt"
	rsync --files-from="$WORK_DIR/names.txt" "$M/" "$WORK_DIR/out/list/" ||
		stress_fail "rsync --files-from of the old data exits with $?"
	rsync -r "$M/" "$WORK_DIR/out/r/" || stress_fail "rsync -r of the old data exits with $?"
	while read -r name; do
		same "$WORK_DIR/old/$name" "$WORK_DIR/out/list/$name" "rsync --files-from of the old data of $name"
		same "$WORK_DIR/old/$name" "$WORK_DIR/out/r/$name" "rsync -r of the old data of $name"
	done < "$WORK_DIR/names.txt"

	i=0
	while read -r name; do
		i=$((i + 1))
		if (((ROUND_SEED + i) % 2)); then
			cp "$D/src/$name" "$M/$name" || stress_fail "cp to $name exits with $?"
		else
			dd if="$D/src/$name" of="$M/$name" bs=$(((ROUND_SEED + i) % 3 == 0 ? 4096 : 65537)) \
				conv=notrunc status=none || stress_fail "dd to $name exits with $?"
		fi
	done < "$WORK_DIR/names.txt"
	drop_caches
	# --ignore-times: the mount shows a constant mtime.
	rsync --ignore-times --files-from="$WORK_DIR/names.txt" "$M/" "$WORK_DIR/out/list/" ||
		stress_fail "rsync --files-from of the new data exits with $?"
	while read -r name; do
		cp "$M/$name" "$WORK_DIR/out/cp/$name" || stress_fail "cp from $name exits with $?"
		dd if="$M/$name" of="$WORK_DIR/out/dd/$name" bs=1000 status=none ||
			stress_fail "dd from $name exits with $?"
		for tool in list cp dd; do
			same "$D/src/$name" "$WORK_DIR/out/$tool/$name" "$tool copy of the new data of $name"
		done
	done < "$WORK_DIR/names.txt"
	stop_fuse "t$STRESS_ROUND" TERM > /dev/null
	cmp "$D/expect.img" "$DEV" > /dev/null || stress_fail "the device differs from expect.img after the unmount"
	# Old data out twice, new data in once and out three times.
	stress_count $((n * 6)) $((bytes * 6))
	log "ok: $n extents ($bytes bytes) through rsync, cp and dd"
	rm -f "$LOG_DIR/fuse-t$STRESS_ROUND.log"
done
