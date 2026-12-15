#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Restore over HTTP: a local http.server serves one file for each extent,
# and wget, curl and aria2c write them to a read-write mount. Then the
# whole device is compared: each extent equals the source, each other byte
# is unchanged. Also: wget run twice on one name, and a mount point that is
# not mounted.
#
# Environment (see also lib.sh):
#   SEED   seed of all random data (default: random, printed)
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
exec > >(tee "$LOG_DIR/http.out") 2>&1

need_root
need_cmd losetup wget curl aria2c python3 setpriv
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
SEED=${SEED:-$RANDOM$RANDOM}
export LC_ALL=C
log "seed $SEED (SEED=$SEED repeats this run)"
wget --version | head -n 1
curl --version | head -n 1
aria2c --version | head -n 1

MIB=$((1024 * 1024))
SIZE=$((64 * MIB))
FC=$E2E_DIR/filecheck.py
PORT=8765
URL=http://127.0.0.1:$PORT
M=$WORK_DIR/mnt
SRV=$WORK_DIR/www

# Source image, extents and the served files.
python3 "$FC" plan "$SEED" "$SIZE" "$WORK_DIR/extents.txt" "$WORK_DIR/zeros.txt"
gen "$SEED" "$SIZE" "$WORK_DIR/src.img"
gen "$((SEED + 1))" "$SIZE" "$WORK_DIR/dev.img"
cp "$WORK_DIR/dev.img" "$WORK_DIR/before.img"
mkdir -p "$SRV"
i=0
tools=(wget curl aria2)
while read -r off len _; do
	dev_get "$WORK_DIR/src.img" "$off" "$len" > "$SRV/$(hx "$off")"
	echo "$off $len ${tools[i % 3]}"
	i=$((i + 1))
done < "$WORK_DIR/extents.txt" > "$WORK_DIR/http-extents.txt"
cp "$WORK_DIR/http-extents.txt" "$LOG_DIR/"
new_loop DEV "$WORK_DIR/dev.img"

(cd "$SRV" && exec python3 -m http.server --bind 127.0.0.1 "$PORT") > "$LOG_DIR/http-server.log" 2>&1 &
PIDS+=("$!")
wait_until "$WAIT_TIMEOUT" "http.server" curl -sf -o /dev/null "$URL/"

# --- 1. Restore with wget, curl and aria2c ----------------------------------
log "=== 1. restore with wget, curl and aria2c"
start_fuse rw "$DEV" "$M" --rw
while read -r off len tool; do
	name=$(hx "$off")
	rc=0
	case $tool in
	wget) wget -q -O "$M/$name" "$URL/$name" || rc=$? ;;
	curl) curl -sf -o "$M/$name" "$URL/$name" || rc=$? ;;
	aria2) aria2c -q --allow-overwrite=false --auto-file-renaming=false \
		-d "$M" -o "$name" "$URL/$name" || rc=$? ;;
	esac
	((rc == 0)) || fail "$tool of $name exits with $rc"
	got=$(stat -c %s "$M/$name" 2> /dev/null || echo missing)
	[[ $got == "$len" ]] || fail "$tool of $name: size $got, want $len"
done < "$WORK_DIR/http-extents.txt"
log "files on the mount: $(find "$M" -mindepth 1 | wc -l), extents: $(wc -l < "$WORK_DIR/http-extents.txt")"
stop_fuse rw TERM
drop_caches
python3 "$FC" compare-copy "$WORK_DIR/http-extents.txt" "$WORK_DIR/zeros.txt" "$WORK_DIR/src.img" \
	"$DEV" "$WORK_DIR/before.img" written | tee "$LOG_DIR/http-compare.txt" ||
	fail "the device after the HTTP restore"

# --- 2. wget two times to one name --------------------------------------------
# The second wget saves to NAME.1, which is not a hex offset: create gives
# EINVAL, wget exits with 3 (file I/O error), and no byte goes elsewhere.
log "=== 2. wget two times to one name"
dd if="$DEV" of="$WORK_DIR/ref.img" bs=1M status=none
read -r off len _ < "$WORK_DIR/http-extents.txt"
name=$(hx "$off")
start_fuse rw2 "$DEV" "$M" --rw
(cd "$M" && wget -q "$URL/$name") || fail "first wget of $name"
rc=0
(cd "$M" && wget -q "$URL/$name") || rc=$?
log "second wget of $name exits with $rc"
((rc == 3)) || fail "second wget of $name: exit code $rc, want 3"
[[ ! -e $M/$name.1 ]] || fail "$name.1 exists on the mount"
stop_fuse rw2 TERM
check_dev "$DEV" "$WORK_DIR/ref.img" "wget two times: only the first write reaches the device"

# --- 3. A mount point with no mount ---------------------------------------
# A directory of root with mode 0555: a client that runs as a user cannot
# write there, and must fail and not report success.
log "=== 3. clients on a mount point with no mount"
U=$WORK_DIR/nomount
mkdir -p "$U"
chmod 0555 "$U"
chmod 755 "$WORK_DIR"
as_nobody() { setpriv --reuid=nobody --regid=nogroup --clear-groups --inh-caps=-all "$@"; }
getent group nogroup > /dev/null || as_nobody() { setpriv --reuid=nobody --regid=nobody --clear-groups --inh-caps=-all "$@"; }
for tool in wget curl aria2; do
	rc=0
	case $tool in
	wget) as_nobody wget -q -O "$U/$name" "$URL/$name" 2> /dev/null || rc=$? ;;
	curl) as_nobody curl -sf -o "$U/$name" "$URL/$name" 2> /dev/null || rc=$? ;;
	aria2) as_nobody aria2c -q -d "$U" -o "$name" "$URL/$name" 2> /dev/null || rc=$? ;;
	esac
	if ((rc == 0)); then
		fail "$tool reports success on a mount point with no mount"
	else
		log "ok: $tool fails with exit code $rc on a mount point with no mount"
	fi
done
[[ -z $(ls -A "$U") ]] || fail "a client wrote into the mount point with no mount"

log "all HTTP checks done"
