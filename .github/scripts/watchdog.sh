#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# watchdog.sh SECONDS CMD...: run CMD as root. When it is still running
# after SECONDS, print where the processes wait and the FUSE connections,
# abort those connections, send SIGQUIT to the Go test binaries for their
# goroutine dumps, and exit with 1.
set -uo pipefail

limit=$1
shift
sudo "$@" &
pid=$!
end=$((SECONDS + limit))
while ((SECONDS < end)); do
	if ! kill -0 "$pid" 2> /dev/null; then
		wait "$pid"
		exit $?
	fi
	sleep 2
done

echo "::error::the command runs longer than $limit s; diagnostics follow"
ps -eo pid,ppid,stat,wchan:32,etime,args --forest
# Match the program path only, not a wrapper that has a test path in its
# arguments (bash, env, sudo).
tests=$(pgrep -f '^[^ ]*\.test( |$)' || true)
for p in $tests; do
	echo "===== test process $p"
	sudo cat "/proc/$p/status"
	for t in /proc/"$p"/task/*; do
		echo "--- task ${t##*/}: $(sudo cat "$t/wchan" 2> /dev/null)"
		sudo cat "$t/stack" 2> /dev/null
	done
done
echo "===== FUSE connections"
for c in /sys/fs/fuse/connections/*; do
	[[ -d $c ]] || continue
	echo "connection ${c##*/}: waiting $(sudo cat "$c/waiting")"
done
grep fuse /proc/self/mountinfo || true
# Abort every connection, so that requests in the kernel end with an error
# and the processes can exit.
for c in /sys/fs/fuse/connections/*; do
	[[ -e $c/abort ]] && echo 1 | sudo tee "$c/abort" > /dev/null
done
# SIGQUIT to the oldest test process only: the Go runtime prints every
# goroutine, and go test prints that output when the binary has exited.
for p in $tests; do
	sudo kill -QUIT "$p" 2> /dev/null
	break
done
for _ in $(seq 60); do
	kill -0 "$pid" 2> /dev/null || break
	sleep 1
done
sudo pkill -KILL -f '^[^ ]*\.test( |$)'
# shellcheck disable=SC2086
sudo kill -KILL "$pid" $tests 2> /dev/null
wait "$pid"
exit 1
