#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Integrity test of ezio-fuse with ordinary file tools, no BitTorrent
# client. Each change goes to the mount and, with dd at the same offset, to a
# reference file. After each step the caches are dropped and the whole loop
# device is compared with the reference, read from the device itself.
#
# Environment (see also lib.sh):
#   SEED            seed of all random data (default: random, printed)
#   SPARSE_EXPECT   cp --sparse=always and dd conv=sparse over zero blocks:
#                   written, kept or detect (default kept: a skipped block
#                   keeps the old disk data, the documented limit)
#   SKIP_FIO=1      leave out the fio step (it says so in the log)
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
exec > >(tee "$LOG_DIR/fileops.out") 2>&1

need_root
need_cmd losetup cmp dd head tail od split sha256sum truncate fallocate stat cp xargs tee python3
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
SEED=${SEED:-$RANDOM$RANDOM}
SPARSE_EXPECT=${SPARSE_EXPECT:-kept}
export LC_ALL=C
log "seed $SEED (SEED=$SEED repeats this run)"
tool_versions

MIB=$((1024 * 1024))
SIZE=$((64 * MIB))
T=$WORK_DIR/t
mkdir -p "$T"

# --- Devices: DEV1 with zero runs inside the extents of the copy test,
# DEV2 as the copy target. Both start as random data.
python3 "$E2E_DIR/filecheck.py" plan "$SEED" "$SIZE" "$WORK_DIR/extents.txt" "$WORK_DIR/zeros.txt"
cp "$WORK_DIR/extents.txt" "$WORK_DIR/zeros.txt" "$LOG_DIR/"
gen "$SEED" "$SIZE" "$WORK_DIR/dev1.img"
python3 "$E2E_DIR/filecheck.py" zero "$WORK_DIR/dev1.img" "$WORK_DIR/zeros.txt"
cp "$WORK_DIR/dev1.img" "$WORK_DIR/ref1"
gen "$((SEED + 1))" "$SIZE" "$WORK_DIR/dev2.img"
cp "$WORK_DIR/dev2.img" "$WORK_DIR/ref2.before"
new_loop DEV1 "$WORK_DIR/dev1.img"
new_loop DEV2 "$WORK_DIR/dev2.img" --sector-size 4096
REF1=$WORK_DIR/ref1
[[ $(blockdev --getsize64 "$DEV1") == "$SIZE" ]] || die "unexpected size of $DEV1"
log "DEV1 $DEV1, DEV2 $DEV2, $SIZE bytes each"
R=$WORK_DIR/ro
M=$WORK_DIR/rw
W=$WORK_DIR/dst

# --- Options that a small tool set (BusyBox) may not have --------------
od_ok=0 split_ok=0
has_option od "-t x1z" od -A x -t x1z -N 4 in && od_ok=1
has_option split "-b" split -b 2 in p && split_ok=1
# A copy method whose option is missing becomes a plain cp; compare-copy
# then holds it to the strict rule.
declare -A METHOD_OK=([cp-never]=1 [cp-sparse]=1 [cp-holesrc]=1 [dd-sparse]=1 [cp-reflink]=1 [xargs]=1)
has_option cp "--sparse=never" cp --sparse=never in out || METHOD_OK[cp-never]=0
has_option cp "--sparse=always" cp --sparse=always in out || METHOD_OK[cp-sparse]=0 METHOD_OK[cp-holesrc]=0
has_option dd "conv=sparse" dd if=in of=out conv=sparse || METHOD_OK[dd-sparse]=0
has_option cp "--reflink=auto" cp --reflink=auto in out || METHOD_OK[cp-reflink]=0
has_option xargs "-P" sh -c 'echo in | xargs -P 2 -I{} cp {} out' || METHOD_OK[xargs]=0
while read -r off len method; do
	[[ ${METHOD_OK[$method]:-1} == 1 ]] || method="cp"
	echo "$off $len $method"
done < "$WORK_DIR/extents.txt" > "$WORK_DIR/extents.run"
mv "$WORK_DIR/extents.run" "$WORK_DIR/extents.txt"
cp "$WORK_DIR/extents.txt" "$LOG_DIR/"

# --- 1. Reads on a read-only mount ---------------------------------------
log "=== 1. reads"
start_fuse ro "$DEV1" "$R" --ro
direct_ok=0
for off in 0 4096 12345 $((SIZE - 100000)); do
	name=$(hx "$off")
	len=$((SIZE - off))
	drop_caches
	dev_get "$DEV1" "$off" "$len" > "$T/exp"
	cat "$R/$name" > "$T/out"
	cmp "$T/out" "$T/exp" || fail "cat $name"
	for bs in 512 4096 1M 12345; do
		dd if="$R/$name" of="$T/out" bs="$bs" status=none
		cmp "$T/out" "$T/exp" || fail "dd bs=$bs of $name"
	done
	head -c 777777 "$R/$name" > "$T/out"
	head -c 777777 "$T/exp" | cmp - "$T/out" || fail "head -c of $name"
	tail -c 54321 "$R/$name" > "$T/out"
	tail -c 54321 "$T/exp" | cmp - "$T/out" || fail "tail -c of $name"
	if ((od_ok)); then
		cmp <(od -A x -t x1z -j 100 -N 4096 "$R/$name") <(od -A x -t x1z -j 100 -N 4096 "$T/exp") ||
			fail "od of $name"
	fi
	if ((split_ok)); then
		rm -rf "$T/parts"
		mkdir "$T/parts"
		split -b 1000000 "$R/$name" "$T/parts/p"
		cat "$T/parts"/p* | cmp - "$T/exp" || fail "split and cat of $name"
	fi
	[[ $(sha256sum < "$R/$name") == $(sha256sum < "$T/exp") ]] || fail "sha256sum of $name"
	if dd if="$R/$name" of="$T/out" bs=4096 count=64 iflag=direct status=none 2> "$T/err"; then
		head -c $((64 * 4096)) "$T/exp" | cmp - "$T/out" || fail "dd iflag=direct of $name"
		direct_ok=1
	else
		log "dd iflag=direct of $name failed: $(cat "$T/err")"
	fi
	log "ok: reads of $name (cat, dd 512/4K/1M/12345, head, tail, od, split, sha256sum)"
done
if ((direct_ok)); then
	log "O_DIRECT reads are supported and correct"
else
	log "O_DIRECT reads are not supported by the mount"
fi
expect_fail "No such device or address" "cat at the device end" cat "$R/$(hx "$SIZE")"
expect_fail "No such device or address" "head past the device end" head -c 1 "$R/$(hx $((SIZE + 4096)))"
expect_fail "No such file or directory" "cat of a malformed name" cat "$R/zz"
[[ -z $(ls -A "$R") ]] || fail "ls of the read-only root is not empty"
log "ok: ls -A of the read-only root is empty"

# --- 2. Copy extents from the read-only mount to a read-write mount ------
# The target device has 4096 byte logical sectors. Zero runs in the source
# make the sparse tools seek, and a skipped block keeps the old disk data.
log "=== 2. copy extents"
start_fuse dst "$DEV2" "$W" --rw
mkdir -p "$T/ext"
xargs_names=()
while read -r off len method; do
	name=$(hx "$off")
	# A name on the read-only mount reaches the device end; head bounds it.
	head -c "$len" "$R/$name" > "$T/ext/$name"
	case $method in
	head) head -c "$len" "$R/$name" > "$W/$name" ;;
	cp) cp "$T/ext/$name" "$W/$name" ;;
	cp-never) cp --sparse=never "$T/ext/$name" "$W/$name" ;;
	cp-sparse) cp --sparse=always "$T/ext/$name" "$W/$name" ;;
	cp-holesrc)
		# Plain cp from a source file with holes.
		cp --sparse=always "$T/ext/$name" "$T/ext/$name.holes"
		cp "$T/ext/$name.holes" "$W/$name"
		;;
	dd-sparse) dd if="$T/ext/$name" of="$W/$name" bs=4096 conv=sparse status=none ;;
	cp-reflink) cp --reflink=auto "$T/ext/$name" "$W/$name" ;;
	cp-p) cp -p "$T/ext/$name" "$W/$name" ;;
	xargs) xargs_names+=("$name") ;;
	*) die "unknown method $method" ;;
	esac
done < "$WORK_DIR/extents.txt"
printf '%s\n' "${xargs_names[@]}" | xargs -P 4 -I{} cp "$T/ext/{}" "$W/{}"
log "ok: ${#xargs_names[@]} copies in parallel with xargs -P 4"
while read -r off len _; do
	got=$(stat -c %s "$W/$(hx "$off")")
	[[ $got == "$len" ]] || fail "size of the copy $(hx "$off") is $got, want $len"
done < "$WORK_DIR/extents.txt"
log "ok: each copy has the length of its extent"
# A sparse copy skips zero blocks, which then read the old disk data;
# compare-copy checks those after the unmount.
while read -r off len method; do
	[[ $method == *sparse* || $method == cp-holesrc ]] && continue
	cmp "$T/ext/$(hx "$off")" "$W/$(hx "$off")" || fail "read back of the $method copy $(hx "$off")"
done < "$WORK_DIR/extents.txt"
log "ok: each copy that writes every byte reads back equal through the mount"
stop_fuse ro TERM
stop_fuse dst TERM
check_dev "$DEV1" "$REF1" "copy: the source device is unchanged"
drop_caches
python3 "$E2E_DIR/filecheck.py" compare-copy "$WORK_DIR/extents.txt" "$WORK_DIR/zeros.txt" \
	"$DEV1" "$DEV2" "$WORK_DIR/ref2.before" "$SPARSE_EXPECT" | tee "$LOG_DIR/copy.txt"

# --- 3. Writes on a read-write mount -------------------------------------
log "=== 3. writes"
start_fuse rw "$DEV1" "$M" --rw
step=10
# dd_case BASE BS SEEK LENGTH: dd conv=notrunc to name BASE at BS*SEEK.
dd_case() {
	local base=$1 bs=$2 seek=$3 len=$4 extra=${5:-}
	step=$((step + 1))
	gen "$((SEED + step))" "$len" "$T/data"
	dd if="$T/data" of="$M/$(hx "$base")" bs="$bs" seek="$seek" conv="notrunc$extra" status=none
	ref_put "$REF1" "$((base + bs * seek))" "$T/data"
	check_dev "$DEV1" "$REF1" "dd bs=$bs seek=$seek conv=notrunc$extra to $(hx "$base"), $len bytes"
}
# The files of the cases do not overlap on the device.
dd_case $((0x10000)) 512 3 10000
dd_case $((0x30039)) 4096 5 70001
dd_case $((0x1000000)) 1048576 2 $((3 * MIB + 77))
dd_case $((0x200000)) 12345 1 50000
dd_case $((0x400003)) 4096 0 9999 ,fsync

step=$((step + 1))
gen "$((SEED + step))" 123457 "$T/data"
cp "$T/data" "$M/500000"
ref_put "$REF1" $((0x500000)) "$T/data"
[[ $(stat -c %s "$M/500000") == 123457 ]] || fail "size after cp onto 500000"
check_dev "$DEV1" "$REF1" "cp onto the existing name 500000 (O_TRUNC)"

step=$((step + 1))
gen "$((SEED + step))" 4097 "$T/data"
cat "$T/data" > "$M/600001"
ref_put "$REF1" $((0x600001)) "$T/data"
check_dev "$DEV1" "$REF1" "cat > 600001"

step=$((step + 1))
gen "$((SEED + step))" 5555 "$T/data"
truncate -s 1000 "$M/700000"
cat "$T/data" >> "$M/700000"
ref_put "$REF1" $((0x700000 + 1000)) "$T/data"
[[ $(stat -c %s "$M/700000") == $((1000 + 5555)) ]] || fail "size after truncate and >>"
check_dev "$DEV1" "$REF1" "truncate -s 1000 then cat >> 700000"

step=$((step + 1))
gen "$((SEED + step))" 65537 "$T/data"
tee "$M/800000" < "$T/data" > /dev/null
ref_put "$REF1" $((0x800000)) "$T/data"
check_dev "$DEV1" "$REF1" "tee 800000"

# --- 4. Sizes, metadata and the name space ---------------------------------
log "=== 4. sizes, metadata, name space"
f=$M/a00000
truncate -s 100 "$f"
[[ $(stat -c %s "$f") == 100 ]] || fail "truncate -s 100"
truncate -s 300000 "$f"
[[ $(stat -c %s "$f") == 300000 ]] || fail "truncate -s 300000"
expect_fail "File too large" "truncate past the device end" truncate -s "$SIZE" "$f"
cmp <(head -c 300000 "$f") <(dev_get "$DEV1" $((0xa00000)) 300000) ||
	fail "a range nobody wrote does not read the disk data"
log "ok: the unwritten 300000 bytes of a00000 read the disk data"
# A large size with no write changes nothing on the device.
truncate -s $((4 * MIB)) "$M/1800000"
check_dev "$DEV1" "$REF1" "truncate smaller, larger and past the end"
fallocate -l 4096 "$M/b00000" || fail "fallocate -l 4096 of a new name"
[[ $(stat -c %s "$M/b00000") == 4096 ]] || fail "fallocate does not grow the file to 4096"
log "ok: fallocate -l 4096 creates the name with size 4096"
expect_fail "Operation not supported" "fallocate --punch-hole" fallocate --punch-hole -o 0 -l 4096 "$M/b00000"
expect_fail "Operation not supported" "fallocate --zero-range" fallocate --zero-range -o 0 -l 4096 "$M/b00000"
expect_fail "No space left on device" "fallocate past the device end" \
	fallocate -l 8192 "$M/$(hx $((SIZE - 4096)))"
check_dev "$DEV1" "$REF1" "fallocate and punch hole"
[[ $(stat -c %s "$M/a00000") == 300000 ]] || fail "stat -c %s of a00000"
stat -f "$M" > "$T/statfs" || fail "stat -f of the mount"
log "stat -f: $(tr -s ' \n' ' ' < "$T/statfs")"
touch "$M/c00000"
[[ $(stat -c %s "$M/c00000") == 0 ]] || fail "touch of a new name: size is not 0"
# rm of a file with a size and no write leaves the device unchanged.
truncate -s 65536 "$M/c00000"
before=$(stat -c '%a %u %g %s %Y' "$M/c00000")
touch "$M/c00000"
chmod 600 "$M/c00000"
chown 0:0 "$M/c00000"
touch -d @1 "$M/c00000"
after=$(stat -c '%a %u %g %s %Y' "$M/c00000")
log "stat of c00000: before [$before] after [$after]"
[[ $before == "$after" ]] || fail "touch, chmod or chown changed the attributes"
check_dev "$DEV1" "$REF1" "touch, chmod, chown"
expect_fail "Operation not permitted" "mv" mv "$M/c00000" "$M/d00000"
expect_fail EEXIST "mkdir of a created name" mkdir "$M/a00000"
expect_fail EPERM "mkdir of a hex name nobody created" mkdir "$M/e00000"
expect_fail EPERM "mkdir of a new name" mkdir "$M/newdir"
ls -A "$M" > "$T/ls"
for n in a00000 b00000 c00000; do
	grep -qx "$n" "$T/ls" || fail "ls does not list the created file $n"
done
log "ok: ls lists the created files ($(wc -l < "$T/ls") names)"
rm "$M/c00000"
[[ ! -e $M/c00000 ]] || fail "c00000 stays after rm"
! grep -qx c00000 < <(ls -A "$M") || fail "ls lists c00000 after rm"
log "ok: rm removes the entry"
check_dev "$DEV1" "$REF1" "mv, rm, mkdir"

# --- 5. Alias names and errors ---------------------------------------------
log "=== 5. alias names and errors"
step=$((step + 1))
gen "$((SEED + step))" 3333 "$T/data"
dd if="$T/data" of="$M/0" conv=notrunc status=none
ref_put "$REF1" 0 "$T/data"
head -c 3333 "$M/0000000000000000" | cmp - "$T/data" || fail "read of 0000000000000000 after a write to 0"
check_dev "$DEV1" "$REF1" "write to 0, read from 0000000000000000"

gen "$((SEED + 99))" 8192 "$T/data"
expect_fail "No space left on device" "dd write past the device end" \
	dd if="$T/data" of="$M/$(hx $((SIZE - 4096)))" bs=4096 seek=1 conv=notrunc status=none
check_dev "$DEV1" "$REF1" "write past the device end"
expect_fail "No space left on device" "dd write across the device end" \
	dd if="$T/data" of="$M/$(hx $((SIZE - 4096)))" bs=8192 conv=notrunc status=none
check_dev "$DEV1" "$REF1" "write across the device end: no byte is written"
expect_fail "No such file or directory" "cat of a malformed name" cat "$M/zz"
expect_fail "Invalid argument" "create of a malformed name" dd if="$T/data" of="$M/zz" status=none
expect_fail "No such device or address" "create at the device end" \
	dd if="$T/data" of="$M/$(hx "$SIZE")" status=none
expect_fail "No such device or address" "create past the device end" \
	dd if="$T/data" of="$M/$(hx $((SIZE + 4096)))" status=none
expect_fail "No such file or directory" "cat of a name nobody created" cat "$M/f00000"
check_dev "$DEV1" "$REF1" "errors"

# --- 6. fio with verify ----------------------------------------------------
log "=== 6. fio"
if [[ ${SKIP_FIO:-0} == 1 ]]; then
	log "SKIP_FIO=1: the fio step is left out"
else
	need_cmd fio
	fio --version
	FIO_OFF=$((32 * MIB))
	for engine in psync mmap; do
		# 4 jobs, each with a file of its own (2 MiB each), created here with
		# the full size so that fio does not lay them out.
		jobs=()
		for j in 0 1 2 3; do
			f=$M/$(hx $((FIO_OFF + j * 2 * MIB)))
			truncate -s $((2 * MIB)) "$f"
			jobs+=(--name="$engine$j" --filename="$f")
		done
		fio --ioengine="$engine" --rw=randwrite --bs=4k --size=2M \
			--verify=crc32c --verify_fatal=1 --do_verify=1 --fallocate=none \
			--randseed="$SEED" --group_reporting --output="$LOG_DIR/fio-$engine.txt" "${jobs[@]}" ||
			{
				cat "$LOG_DIR/fio-$engine.txt"
				fail "fio $engine"
			}
		grep -E 'err=|WRITE:|READ:' "$LOG_DIR/fio-$engine.txt" || true
		# fio checked its own data; the reference takes it over, and the rest
		# of the device must be unchanged.
		dev_get "$DEV1" "$FIO_OFF" $((8 * MIB)) > "$T/fio"
		ref_put "$REF1" "$FIO_OFF" "$T/fio"
		check_dev "$DEV1" "$REF1" "fio $engine verify=crc32c, 4 jobs; rest of the device unchanged"
		FIO_OFF=$((FIO_OFF + 8 * MIB))
	done
fi

# --- 7. Remount --------------------------------------------------------------
log "=== 7. remount"
stop_fuse rw TERM
check_dev "$DEV1" "$REF1" "unmount"
start_fuse rw2 "$DEV1" "$M" --rw
[[ -z $(ls -A "$M") ]] || fail "a new read-write mount lists files"
[[ ! -e $M/700000 ]] || fail "700000 exists after remount"
log "ok: the read-write remount is empty"
stop_fuse rw2 TERM
start_fuse ro2 "$DEV1" "$R" --ro
[[ $(sha256sum < "$R/0") == $(sha256sum < "$REF1") ]] || fail "data after remount"
[[ $(stat -c %s "$R/700000") == $((SIZE - 0x700000)) ]] || fail "size of 700000 on the read-only mount"
log "ok: same data and default sizes on a read-only remount"
stop_fuse ro2 TERM
check_dev "$DEV1" "$REF1" "final"

# --- 8. --offset that is not aligned -----------------------------------------
log "=== 8. --offset 12345"
OFF=12345
start_fuse off-ro "$DEV1" "$R" --ro --offset "$OFF"
[[ $(stat -c %s "$R/0") == $((SIZE - OFF)) ]] || fail "--offset $OFF: size of 0"
cmp "$R/0" <(dev_get "$DEV1" "$OFF" $((SIZE - OFF))) || fail "--offset $OFF: read of 0"
cmp "$R/3" <(dev_get "$DEV1" $((OFF + 3)) $((SIZE - OFF - 3))) || fail "--offset $OFF: read of 3"
stop_fuse off-ro TERM
start_fuse off-rw "$DEV1" "$M" --rw --offset "$OFF"
step=$((step + 1))
gen "$((SEED + step))" 70001 "$T/data"
dd if="$T/data" of="$M/0" bs=4096 conv=notrunc status=none
ref_put "$REF1" "$OFF" "$T/data"
dd if="$T/data" of="$M/1000" bs=12345 conv=notrunc,fsync status=none
ref_put "$REF1" $((OFF + 0x1000)) "$T/data"
expect_fail ENOSPC "--offset $OFF: write past the served end" \
	dd if="$T/data" of="$M/$(hx $((SIZE - OFF - 4096)))" bs=8192 conv=notrunc status=none
stop_fuse off-rw TERM
check_dev "$DEV1" "$REF1" "--offset $OFF: writes land at offset + name; no byte before $OFF changes"
log "all file tool checks passed"
