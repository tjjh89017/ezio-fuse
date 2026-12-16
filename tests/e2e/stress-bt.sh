#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Stress job "BT": repeated transfers of transfer.sh with 1 KiB ext4 blocks
# (many small extents) and ezio-fuse on both sides. The pairs take turns:
# libtorrent, qBittorrent, libtorrent, Transmission. Every second turn of all
# pairs runs the daemons with GOMAXPROCS=1 and GOGC=1, so that each pair runs
# with both settings. The peers use TCP, the default of transfer.sh: uTP
# stalls of 60 s would cost rounds.
#
# Environment: EZIO_SRC as for transfer.sh.
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=stress-lib.sh
source "$E2E_DIR/stress-lib.sh"
exec > >(tee "$LOG_DIR/stress-bt.out") 2>&1

need_root
[[ -x $EZIO_FUSE_BIN ]] || die "ezio-fuse binary not found: $EZIO_FUSE_BIN"
stress_begin bt

clients=(libtorrent qbittorrent libtorrent transmission)
while stress_next; do
	client=${clients[$((STRESS_ROUND % 4))]}
	go_env=()
	((STRESS_ROUND / 4 % 2)) || go_env=(GOMAXPROCS=1 GOGC=1)
	log "$client -> $client ${go_env[*]}"
	dir=$LOG_DIR/round-$STRESS_ROUND
	rc=0
	env "${go_env[@]}" LOG_DIR="$dir" WORK_DIR= BLOCK_SIZE=1024 FILL_SEED="$ROUND_SEED" \
		bash "$E2E_DIR/transfer.sh" "$client" "$client" > "$dir.txt" 2>&1 || rc=$?
	grep -E 'download took|compared|FAIL' "$dir.txt" || true
	((rc == 0)) || stress_fail "transfer.sh $client $client exits with $rc; see round-$STRESS_ROUND.txt"
	bytes=$(sed -n 's/.*compared [0-9]* extents (\([0-9]*\) bytes).*/\1/p' "$dir.txt" | head -n 1)
	stress_count 1 "${bytes:-0}"
	# Keep the logs of failed rounds only.
	rm -rf "$dir" "$dir.txt"
done
