#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# stress-go.sh ENV...: repeat the tests of internal/filesystem as root with -race
# and -shuffle=on, under each GOMAXPROCS (1, 2, 4) and GOGC (1, 100) in turn,
# until MINUTES (default 30) are over. Each round runs under watchdog.sh, so
# that a hang prints where it waits. The first failure stops the loop.
# SEED (default random) gives the shuffle seed SEED + round; ROUND repeats
# one round. ENV is the env command that gives root the Go of the runner.
set -euo pipefail

MINUTES=${MINUTES:-30}
SEED=${SEED:-$RANDOM$RANDOM}
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
procs=(1 2 4)
gcs=(1 100)
start=$SECONDS
round=0
echo "stress go: $MINUTES min, seed $SEED${ROUND:+, only round $ROUND}"
while :; do
	if [[ -n ${ROUND:-} ]]; then
		((round == 0)) || break
		round=$ROUND
	else
		((SECONDS - start < MINUTES * 60)) || break
		round=$((round + 1))
	fi
	p=${procs[$((round % 3))]}
	g=${gcs[$((round / 3 % 2))]}
	shuffle=$((SEED + round))
	echo "--- round $round: GOMAXPROCS=$p GOGC=$g -shuffle=$shuffle"
	# One pass takes 1 min or less; the watchdog fires before go test ends
	# the process at its own timeout.
	if ! bash "$dir/watchdog.sh" 240 "$@" "GOMAXPROCS=$p" "GOGC=$g" \
		go test -race -count=1 -shuffle="$shuffle" -timeout 5m ./internal/filesystem; then
		echo "FAIL in round $round (seed $SEED)"
		echo "repeat: sudo GOMAXPROCS=$p GOGC=$g go test -race -count=1 -shuffle=$shuffle ./internal/filesystem"
		echo "STRESS go: $round rounds, $round test passes, 0 bytes, 1 failure(s), seed $SEED, $((SECONDS - start)) s"
		exit 1
	fi
done
echo "STRESS go: $round rounds, $round test passes, 0 bytes, 0 failure(s), seed $SEED, $((SECONDS - start)) s"
