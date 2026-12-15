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
need_cmd losetup mkfs.ext4 python3 sha256sum
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
# --- 0. --help and no arguments.
rc=0
timeout 10 "$EZIO_FUSE_BIN" --help > "$LOG_DIR/help.txt" 2> "$LOG_DIR/help.err" || rc=$?
((rc == 0)) || fail "--help exits with $rc"
[[ -s $LOG_DIR/help.txt ]] || fail "--help prints nothing on stdout"
log "ok: --help exits with 0 and prints $(wc -l < "$LOG_DIR/help.txt") lines on stdout"
rc=0
timeout 10 "$EZIO_FUSE_BIN" > "$LOG_DIR/noargs.out" 2>&1 || rc=$?
((rc == 2)) || fail "no arguments: exit code $rc, want 2"
log "ok: no arguments exit with 2"
rc=0
timeout 10 "$EZIO_FUSE_BIN" --ro --rw --device /dev/null "$WORK_DIR" > "$LOG_DIR/ro-rw.out" 2>&1 || rc=$?
((rc == 2)) || fail "--ro with --rw: exit code $rc, want 2"
log "ok: --ro with --rw is a usage error with exit code 2"

MNT=$WORK_DIR/mnt
DATA_IMG=$WORK_DIR/data.img
random_file "$DATA_IMG" 64
new_loop DEV "$DATA_IMG"
log "data device $DEV, $(blockdev --getsize64 "$DEV") bytes"

# --- 1. A block device with a mounted file system: read-write mode fails.
log "=== 1. read-write on a mounted file system fails"
truncate -s 32M "$WORK_DIR/fs.img"
new_loop FS_DEV "$WORK_DIR/fs.img"
mkfs.ext4 -F -q "$FS_DEV"
mkdir -p "$WORK_DIR/fs"
mount "$FS_DEV" "$WORK_DIR/fs"
MOUNTS+=("$WORK_DIR/fs")
mkdir -p "$MNT"
"$EZIO_FUSE_BIN" --device "$FS_DEV" --rw "$MNT" < /dev/null > "$LOG_DIR/fuse-excl.log" 2>&1 &
pid=$!
PIDS+=("$pid")
wait_exit "$pid" "$WAIT_TIMEOUT" "ezio-fuse on a mounted file system"
((EXIT_RC != 0)) || fail "ezio-fuse --rw on a mounted file system exited with 0"
! is_mounted "$MNT" || fail "ezio-fuse mounted a device that holds a mounted file system"
log "ok: exit code $EXIT_RC, no mount"
umount "$WORK_DIR/fs"

# --- 1b. Fast cycles: SIGTERM at once after the "mounted" line.
log "=== 1b. 20 fast mount and SIGTERM cycles"
POLL=0.01
for i in $(seq 20); do
	start_fuse "cycle$i" "$DEV" "$MNT"
	stop_fuse "cycle$i" TERM
done
POLL=0.5
log "ok: 20 cycles, each with exit code 0 and no mount left"

# --- 2. Default mode is read-only; contract checks of a read-only mount.
log "=== 2. default mode is read-only"
sha_before=$(dev_sha "$DEV")
start_fuse ro "$DEV" "$MNT"
python3 "$E2E_DIR/fsops.py" ro "$MNT" "$DEV"
stop_fuse ro TERM
[[ $(dev_sha "$DEV") == "$sha_before" ]] || fail "the read-only mount changed the device"
log "ok: device unchanged"

# --- 3. Read-write mode: writes reach the device; exclusive open.
log "=== 3. read-write mode"
cp "$DATA_IMG" "$WORK_DIR/before.img"
start_fuse rw "$DEV" "$MNT" --rw
mkdir -p "$WORK_DIR/mnt2"
"$EZIO_FUSE_BIN" --device "$DEV" --rw "$WORK_DIR/mnt2" < /dev/null \
	> "$LOG_DIR/fuse-second.log" 2>&1 &
pid=$!
PIDS+=("$pid")
MOUNTS+=("$WORK_DIR/mnt2")
wait_exit "$pid" "$WAIT_TIMEOUT" "second read-write ezio-fuse"
((EXIT_RC != 0)) || fail "a second read-write ezio-fuse on the same device exited with 0"
! is_mounted "$WORK_DIR/mnt2" || fail "a second read-write ezio-fuse mounted the same device"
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
alive "${FUSE_PID[busy]}" || fail "SIGTERM on a busy mount ended the daemon"
is_mounted "$MNT" || fail "SIGTERM on a busy mount removed the mount"
head -c 4096 "$MNT/2000" > /dev/null || fail "the mount does not serve reads after the failed unmount"
log "ok: daemon and mount stay after SIGTERM on a busy mount"
exec 9<&-
umount "$MNT"
wait_exit "${FUSE_PID[busy]}" "$WAIT_TIMEOUT" "ezio-fuse after external umount"
((EXIT_RC == 0)) || fail "ezio-fuse exited with $EXIT_RC after an external umount"
log "ok: external umount ended the daemon with exit code 0"

# --- 5. Without root: access to the loop device only by an ACL -------------
log "=== 5. without root"
need_cmd setfacl setpriv fusermount3 useradd
USER1=e2e-fuse
USER2=e2e-other
for u in "$USER1" "$USER2"; do
	id -u "$u" > /dev/null 2>&1 || useradd -M -N -s /usr/sbin/nologin "$u"
	UNDO+=("userdel $u 2> /dev/null")
done
id "$USER1"
grep -qw disk < <(id -nG "$USER1") && die "$USER1 is in the group disk"
sudo -l -U "$USER1" 2>&1 | head -n 3 || true
ls -l "$(command -v fusermount3)" "$DEV"
# The user reaches its files only below a directory it may enter.
chmod 755 "$WORK_DIR"
# The AppArmor profile of fusermount3 (Ubuntu) allows a user mount only
# below $HOME, /mnt, /media, /run/user/UID and /tmp.
U=$(mktemp -d /tmp/ezio-fuse-user.XXXXXX)
UNDO+=("rm -rf '$U'")
chmod 755 "$U"
mkdir -p "$U/m" "$U/m2"
install -m 755 "$EZIO_FUSE_BIN" "$U/ezio-fuse"
chown -R "$USER1:" "$U"
# Coverage data of the user daemons: a directory of the user, because a
# file of root in a sticky directory cannot be replaced.
ROOT_COVDIR=${GOCOVERDIR:-}
if [[ -n ${GOCOVERDIR:-} ]]; then
	mkdir -p "$GOCOVERDIR/$USER1"
	chown "$USER1:" "$GOCOVERDIR/$USER1"
	export GOCOVERDIR=$GOCOVERDIR/$USER1
fi
ROOT_BIN=$EZIO_FUSE_BIN
EZIO_FUSE_BIN=$U/ezio-fuse
# as USER CMD...: run without any capability; setpriv execs, so the pid of a
# background job is the pid of the command.
as() {
	local u=$1
	shift
	setpriv --reuid="$u" --regid="$(id -g "$u")" --init-groups --inh-caps=-all \
		env HOME=/ "$@"
}
FUSE_PREFIX=(setpriv --reuid="$USER1" --regid="$(id -g "$USER1")" --init-groups --inh-caps=-all)

# start_user_fail NAME WANT FLAG...: the start as USER1 must fail and log WANT.
start_user_fail() {
	local name=$1 want=$2 pid
	shift 2
	"${FUSE_PREFIX[@]}" "$EZIO_FUSE_BIN" --device "$DEV" "$@" < /dev/null \
		> "$LOG_DIR/fuse-$name.log" 2>&1 &
	pid=$!
	PIDS+=("$pid")
	wait_exit "$pid" "$WAIT_TIMEOUT" "ezio-fuse $name"
	((EXIT_RC != 0)) || fail "$name: ezio-fuse exited with 0, expected a failure"
	log "$name: exit code $EXIT_RC: $(tr '\n' ' ' < "$LOG_DIR/fuse-$name.log" | cut -c1-300)"
	grep -qiF "$want" "$LOG_DIR/fuse-$name.log" || fail "$name: the log does not say \"$want\""
}

caps() {
	grep -E '^Cap(Inh|Prm|Eff|Bnd|Amb)' "/proc/$1/status"
	[[ $(awk '/^CapEff/ {print $2}' "/proc/$1/status") == 0000000000000000 ]] ||
		fail "the daemon has an effective capability"
	[[ $(awk '/^CapPrm/ {print $2}' "/proc/$1/status") == 0000000000000000 ]] ||
		fail "the daemon has a permitted capability"
}

# 5a. ACL r: read-only works, read-write fails.
setfacl -m "u:$USER1:r" "$DEV"
getfacl -p "$DEV"
start_fuse u-ro "$DEV" "$U/m"
caps "${FUSE_PID[u-ro]}"
as "$USER1" head -c 1048576 "$U/m/1000" > "$WORK_DIR/u.out"
dev_get "$DEV" 4096 1048576 | cmp - "$WORK_DIR/u.out" || fail "read as $USER1"
log "ok: ACL r: read-only mount as $USER1 reads the device data"

# 5d. Without --allow-other no other user reads, root included.
expect_fail "Permission denied" "read by root without --allow-other" head -c 1 "$U/m/1000"
expect_fail "Permission denied" "read by $USER2 without --allow-other" \
	as "$USER2" head -c 1 "$U/m/1000"
stop_fuse u-ro TERM
start_user_fail u-rw-denied "permission denied" --rw "$U/m"
! is_mounted "$U/m" || fail "a mount stays after the failed start"

# 5b. ACL rw: read-write works, fsync works, SIGTERM and fusermount3 -u end it.
setfacl -m "u:$USER1:rw" "$DEV"
cp "$DATA_IMG" "$WORK_DIR/before.img"
drop_caches
dev_get "$DEV" 0 "$(blockdev --getsize64 "$DEV")" > "$WORK_DIR/before.img"
gen 4242 12345 "$WORK_DIR/u.data"
chmod 644 "$WORK_DIR/u.data"
start_fuse u-rw "$DEV" "$U/m" --rw
caps "${FUSE_PID[u-rw]}"
as "$USER1" dd if="$WORK_DIR/u.data" of="$U/m/200001" conv=notrunc,fsync status=none ||
	fail "write with fsync as $USER1"
stop_fuse u-rw TERM
ref_put "$WORK_DIR/before.img" $((0x200001)) "$WORK_DIR/u.data"
check_dev "$DEV" "$WORK_DIR/before.img" "ACL rw: write as $USER1 reaches the device"
start_fuse u-rw2 "$DEV" "$U/m" --rw
as "$USER1" fusermount3 -u "$U/m"
wait_exit "${FUSE_PID[u-rw2]}" "$WAIT_TIMEOUT" "ezio-fuse after fusermount3 -u"
((EXIT_RC == 0)) || fail "ezio-fuse exited with $EXIT_RC after fusermount3 -u"
log "ok: fusermount3 -u ends the daemon with exit code 0"

# 5c. No ACL: the start fails with a clear error.
setfacl -x "u:$USER1" "$DEV"
start_user_fail u-noacl "permission denied" "$U/m"

# 5d. --allow-other needs user_allow_other in /etc/fuse.conf.
setfacl -m "u:$USER1:rw" "$DEV"
cp -a /etc/fuse.conf "$WORK_DIR/fuse.conf.orig" 2> /dev/null || : > "$WORK_DIR/fuse.conf.orig"
UNDO+=("cp '$WORK_DIR/fuse.conf.orig' /etc/fuse.conf")
sed -i '/^[[:space:]]*user_allow_other/d' /etc/fuse.conf
start_user_fail u-ao-denied "allow_other" --allow-other "$U/m"
echo user_allow_other >> /etc/fuse.conf
start_fuse u-ao "$DEV" "$U/m" --rw --allow-other
gen 4343 777 "$WORK_DIR/u2.data"
chmod 644 "$WORK_DIR/u2.data"
as "$USER2" dd if="$WORK_DIR/u2.data" of="$U/m/300003" conv=notrunc status=none ||
	fail "write by $USER2 with --allow-other"
as "$USER2" cat "$U/m/300003" | cmp - "$WORK_DIR/u2.data" || fail "read by $USER2 with --allow-other"
stop_fuse u-ao TERM
ref_put "$WORK_DIR/before.img" $((0x300003)) "$WORK_DIR/u2.data"
check_dev "$DEV" "$WORK_DIR/before.img" "--allow-other: $USER2 reads and writes"
cp "$WORK_DIR/fuse.conf.orig" /etc/fuse.conf

# 5e. A mount point of root fails.
mkdir -p "$U/rootmnt"
chown root: "$U/rootmnt"
chmod 755 "$U/rootmnt"
start_user_fail u-rootmnt "" "$U/rootmnt"
! is_mounted "$U/rootmnt" || fail "mounted on a mount point of root"
log "ok: a mount point of root fails"
FUSE_PREFIX=()
EZIO_FUSE_BIN=$ROOT_BIN
[[ -z $ROOT_COVDIR ]] || export GOCOVERDIR=$ROOT_COVDIR

# --- 6. Signals and short options ---------------------------------------
log "=== 6. signals and short options"
rc=0
timeout 10 "$EZIO_FUSE_BIN" -h > "$LOG_DIR/help-short.txt" 2>&1 || rc=$?
((rc == 0)) || fail "-h exits with $rc"
rc=0
timeout 10 "$EZIO_FUSE_BIN" -v > "$LOG_DIR/version.txt" 2>&1 || rc=$?
((rc == 0)) || fail "-v exits with $rc"
log "ok: -h and -v exit with 0; version: $(head -n 1 "$LOG_DIR/version.txt")"

start_fuse_args short "$MNT" -d "$DEV" -w -a "$MNT"
grep -q 'allow_other' /proc/mounts && log "allow_other is in the mount options" || true
ls -A "$MNT" > /dev/null
stop_fuse short TERM
log "ok: -d DEV -w -a"

start_fuse hup "$DEV" "$MNT"
stop_fuse hup HUP
start_fuse int "$DEV" "$MNT"
stop_fuse int INT

# nohup: SIGHUP is ignored, SIGTERM still unmounts.
FUSE_PREFIX=(nohup)
start_fuse nohup "$DEV" "$MNT"
FUSE_PREFIX=()
kill -HUP "${FUSE_PID[nohup]}"
sleep 2
alive "${FUSE_PID[nohup]}" || fail "SIGHUP ended a daemon under nohup"
is_mounted "$MNT" || fail "SIGHUP removed the mount of a daemon under nohup"
log "ok: a daemon under nohup ignores SIGHUP"
stop_fuse nohup TERM

# stderr into a pipe whose reader is gone.
mkfifo "$WORK_DIR/err.fifo"
cat "$WORK_DIR/err.fifo" > "$LOG_DIR/fuse-pipe.log" &
reader=$!
PIDS+=("$reader")
"$EZIO_FUSE_BIN" --device "$DEV" "$MNT" < /dev/null > "$WORK_DIR/err.fifo" 2>&1 &
FUSE_PID[pipe]=$!
FUSE_MNT[pipe]=$MNT
PIDS+=("${FUSE_PID[pipe]}")
wait_until "$WAIT_TIMEOUT" "ezio-fuse pipe mount" fuse_ready pipe
kill "$reader"
wait_exit "$reader" 10 "pipe reader"
stop_fuse pipe TERM
log "ok: SIGTERM with a broken stderr pipe unmounts with exit code 0"

# Several SIGTERM at once after a large write.
gen 777 $((32 * 1024 * 1024)) "$WORK_DIR/big.data"
drop_caches
dev_get "$DEV" 0 "$(blockdev --getsize64 "$DEV")" > "$WORK_DIR/before.img"
start_fuse burst "$DEV" "$MNT" --rw
dd if="$WORK_DIR/big.data" of="$MNT/100000" bs=1M conv=notrunc status=none
for _ in 1 2 3 4 5; do
	kill -TERM "${FUSE_PID[burst]}" 2> /dev/null || true
done
wait_exit "${FUSE_PID[burst]}" "$WAIT_TIMEOUT" "ezio-fuse after a burst of SIGTERM"
((EXIT_RC == 0)) || fail "ezio-fuse exited with $EXIT_RC after a burst of SIGTERM"
! is_mounted "$MNT" || fail "a mount stays after a burst of SIGTERM"
ref_put "$WORK_DIR/before.img" $((0x100000)) "$WORK_DIR/big.data"
check_dev "$DEV" "$WORK_DIR/before.img" "burst of SIGTERM after a 32 MiB write"


# --- 7. --offset ------------------------------------------------------------
log "=== 7. --offset"
DSIZE=$(blockdev --getsize64 "$DEV")
# Not decimal, a hex-looking number without 0x, negative: usage errors (2).
for bad in AABBCC 0000000000100000 -1 0x 1e3; do
	rc=0
	timeout 10 "$EZIO_FUSE_BIN" --device "$DEV" --offset "$bad" "$MNT" > "$LOG_DIR/offset-bad.out" 2>&1 || rc=$?
	((rc == 2)) || fail "--offset $bad: exit code $rc, want 2"
	! is_mounted "$MNT" || fail "--offset $bad mounted"
	log "--offset $bad: exit code $rc: $(sed -n 1p "$LOG_DIR/offset-bad.out")"
done
# At or past the device end: exit 1 before the mount.
for bad in "$DSIZE" $((DSIZE + 1)) "0x$(printf '%x' "$DSIZE")"; do
	rc=0
	timeout 10 "$EZIO_FUSE_BIN" --device "$DEV" --offset "$bad" "$MNT" > "$LOG_DIR/offset-end.out" 2>&1 || rc=$?
	((rc == 1)) || fail "--offset $bad at or past the end: exit code $rc, want 1"
	! is_mounted "$MNT" || fail "--offset $bad mounted"
done
log "ok: invalid --offset values are refused"
# Valid values: decimal, hex with 0x and the short option give the same view.
for good in 1048576 0x100000; do
	start_fuse_args off "$MNT" --device "$DEV" --offset "$good" "$MNT"
	got=$(stat -c %s "$MNT/0")
	[[ $got == $((DSIZE - 1048576)) ]] || fail "--offset $good: size of 0 is $got"
	head -c 65536 "$MNT/1000" | cmp - <(dev_get "$DEV" $((1048576 + 0x1000)) 65536) ||
		fail "--offset $good: name 1000 does not read device byte 1048576 + 0x1000"
	stop_fuse off TERM
done
start_fuse_args off "$MNT" -d "$DEV" -o $((DSIZE - 4096)) "$MNT"
[[ $(stat -c %s "$MNT/0") == 4096 ]] || fail "-o DSIZE-4096: size of 0 is not 4096"
stop_fuse off TERM
log "ok: --offset 1048576, 0x100000 and -o select the served area"

log "all CLI checks passed"
