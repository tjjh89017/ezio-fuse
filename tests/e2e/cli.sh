#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Command line test of ezio-fuse on loop devices: the modes, the error codes
# of the contract, the exclusive open, and the stop by signal and by umount.
# Run as root. See lib.sh for the environment.
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
exec > >(tee "$LOG_DIR/cli.out") 2>&1

need_root
need_cmd losetup mkfs.ext4 mountpoint python3 sha256sum
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
# For the logs only: the help text and the version of the binary under test.
timeout 10 "$EZIO_FUSE_BIN" --help > "$LOG_DIR/help.txt" 2>&1 || true

MNT=$WORK_DIR/mnt
DATA_IMG=$WORK_DIR/data.img
random_file "$DATA_IMG" 64
DEV=$(new_loop "$DATA_IMG")
log "data device $DEV, $(blockdev --getsize64 "$DEV") bytes"

# --- 1. A block device with a mounted file system: read-write mode fails.
log "=== 1. read-write on a mounted file system fails"
truncate -s 32M "$WORK_DIR/fs.img"
FS_DEV=$(new_loop "$WORK_DIR/fs.img")
mkfs.ext4 -F -q "$FS_DEV"
mkdir -p "$WORK_DIR/fs"
mount "$FS_DEV" "$WORK_DIR/fs"
MOUNTS+=("$WORK_DIR/fs")
mkdir -p "$MNT"
"$EZIO_FUSE_BIN" --device "$FS_DEV" --read-write "$MNT" < /dev/null > "$LOG_DIR/fuse-excl.log" 2>&1 &
pid=$!
PIDS+=("$pid")
wait_exit "$pid" "$WAIT_TIMEOUT" "ezio-fuse on a mounted file system"
((EXIT_RC != 0)) || die "ezio-fuse --read-write on a mounted file system exited with 0"
! mountpoint -q "$MNT" || die "ezio-fuse mounted a device that holds a mounted file system"
log "ok: exit code $EXIT_RC, no mount"
umount "$WORK_DIR/fs"

# --- 2. Default mode is read-only; contract checks of a read-only mount.
log "=== 2. default mode is read-only"
sha_before=$(dev_sha "$DEV")
start_fuse ro "$DEV" "$MNT"
python3 "$E2E_DIR/fsops.py" ro "$MNT" "$DEV"
stop_fuse ro TERM
[[ $(dev_sha "$DEV") == "$sha_before" ]] || die "the read-only mount changed the device"
log "ok: device unchanged"

# --- 3. Read-write mode: writes reach the device; exclusive open.
log "=== 3. read-write mode"
cp "$DATA_IMG" "$WORK_DIR/before.img"
start_fuse rw "$DEV" "$MNT" --read-write
mkdir -p "$WORK_DIR/mnt2"
"$EZIO_FUSE_BIN" --device "$DEV" --read-write "$WORK_DIR/mnt2" < /dev/null \
	> "$LOG_DIR/fuse-second.log" 2>&1 &
pid=$!
PIDS+=("$pid")
MOUNTS+=("$WORK_DIR/mnt2")
wait_exit "$pid" "$WAIT_TIMEOUT" "second read-write ezio-fuse"
((EXIT_RC != 0)) || die "a second read-write ezio-fuse on the same device exited with 0"
! mountpoint -q "$WORK_DIR/mnt2" || die "a second read-write ezio-fuse mounted the same device"
log "ok: second read-write instance refused with exit code $EXIT_RC"
python3 "$E2E_DIR/fsops.py" rw "$MNT" "$DEV" "$WORK_DIR/writes.json"
stop_fuse rw INT
python3 "$E2E_DIR/fsops.py" check-dev "$DEV" "$WORK_DIR/before.img" "$WORK_DIR/writes.json"

# --- 4. SIGTERM on a busy mount keeps the daemon; external umount ends it.
log "=== 4. busy mount and external umount"
start_fuse busy "$DEV" "$MNT"
exec 9< "$MNT/1000"
kill -TERM "${FUSE_PID[busy]}"
sleep 3
alive "${FUSE_PID[busy]}" || die "SIGTERM on a busy mount ended the daemon"
mountpoint -q "$MNT" || die "SIGTERM on a busy mount removed the mount"
head -c 4096 "$MNT/2000" > /dev/null || die "the mount does not serve reads after the failed unmount"
log "ok: daemon and mount stay after SIGTERM on a busy mount"
exec 9<&-
umount "$MNT"
wait_exit "${FUSE_PID[busy]}" "$WAIT_TIMEOUT" "ezio-fuse after external umount"
((EXIT_RC == 0)) || die "ezio-fuse exited with $EXIT_RC after an external umount"
log "ok: external umount ended the daemon with exit code 0"

log "all CLI checks passed"
