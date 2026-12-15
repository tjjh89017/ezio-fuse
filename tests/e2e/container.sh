#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Run the file tool tests in a container of another distribution.
#
# The runner starts it with docker run --privileged, the repository at /src
# (read-only), the log directory at /logs and /dev of the host. Only the
# packages that the scripts need are installed; the file tools stay those of
# the image (BusyBox on Alpine).
set -eu

retry() {
	n=0
	until "$@"; do
		n=$((n + 1))
		[ "$n" -lt 5 ] || return 1
		echo "retry $n of: $*"
		sleep 10
	done
}

if command -v apt-get > /dev/null; then
	export DEBIAN_FRONTEND=noninteractive
	retry sh -c 'apt-get update -q && apt-get install -y -q --no-install-recommends \
		bash python3 rsync util-linux mount fio'
elif command -v dnf > /dev/null; then
	retry dnf install -y -q bash python3 rsync util-linux diffutils findutils fio
elif command -v apk > /dev/null; then
	retry apk add -q bash python3 rsync util-linux fio
else
	echo "no known package manager" >&2
	exit 1
fi

cd /src
rc=0
bash tests/e2e/fileops.sh || rc=1
bash tests/e2e/rsync.sh || rc=1
exit "$rc"
