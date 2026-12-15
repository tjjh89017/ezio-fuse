# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=bash
# Shared loop of the stress jobs. Source it after lib.sh.
#
# Environment:
#   MINUTES  run time of the job (default 30); the round that runs at the
#            end finishes
#   SEED     base seed (default random); round N uses SEED + N
#   ROUND    run only this round, to repeat a failure

STRESS_SCRIPT=${0##*/}
MINUTES=${MINUTES:-30}
SEED=${SEED:-$RANDOM$RANDOM}
STRESS_ROUND=0
STRESS_OPS=0
STRESS_BYTES=0
STRESS_START=$SECONDS

# stress_begin NAME: print the seed and start the resource samples.
stress_begin() {
	STRESS_NAME=$1
	log "stress $STRESS_NAME: $MINUTES min, seed $SEED${ROUND:+, only round $ROUND}"
	python3 "$E2E_DIR/procwatch.py" sample "$LOG_DIR/procwatch.txt" 5 &
	PIDS+=("$!")
	STRESS_WATCH=$!
	trap stress_report EXIT
}

# stress_next: start the next round and set ROUND_SEED; false when the
# time is over.
stress_next() {
	if [[ -n ${ROUND:-} ]]; then
		((STRESS_ROUND == 0)) || return 1
		STRESS_ROUND=$ROUND
	else
		((SECONDS - STRESS_START < MINUTES * 60)) || return 1
		STRESS_ROUND=$((STRESS_ROUND + 1))
	fi
	ROUND_SEED=$((SEED + STRESS_ROUND))
	log "--- round $STRESS_ROUND, seed $ROUND_SEED"
}

# stress_count OPS BYTES: add the work of a round.
stress_count() {
	STRESS_OPS=$((STRESS_OPS + $1))
	STRESS_BYTES=$((STRESS_BYTES + $2))
}

# stress_fail MESSAGE: stop the job at once. A failed round is never retried.
stress_fail() {
	FAILURES+=("round $STRESS_ROUND: $1")
	log "FAIL in round $STRESS_ROUND (seed $SEED): $1"
	log "repeat: sudo SEED=$SEED ROUND=$STRESS_ROUND bash tests/e2e/$STRESS_SCRIPT"
	exit 1
}

# stress_report: the result line of the job summary and the resource check,
# then the cleanup of lib.sh.
stress_report() {
	local rc=$? failures=${#FAILURES[@]}
	set +e
	kill "$STRESS_WATCH" 2> /dev/null
	if [[ -s $LOG_DIR/procwatch.txt ]] &&
		! python3 "$E2E_DIR/procwatch.py" check "$LOG_DIR/procwatch.txt"; then
		FAILURES+=("a daemon grows in open files or memory")
		failures=${#FAILURES[@]}
	fi
	log "STRESS $STRESS_NAME: $STRESS_ROUND rounds, $STRESS_OPS operations, $STRESS_BYTES bytes, $failures failure(s), seed $SEED, $((SECONDS - STRESS_START)) s"
	(exit "$rc")
	cleanup
}
