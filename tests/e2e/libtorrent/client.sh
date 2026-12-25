# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=bash
# The libtorrent 2.1 client in a container. Source this file; the
# functions need lib.sh.

LT21_IMAGE=${LT21_IMAGE:-ezio-fuse-e2e-libtorrent-2.1}
# Earlier 2.1 versions have bugs in the pread disk I/O.
LT21_MIN_VERSION=2.1.3
# More options of docker run, for example a CPU set.
LT21_OPTIONS=()

# lt21_version: set LT21_VERSION to the version of the library in the image.
lt21_version() {
	need_cmd docker
	docker image inspect "$LT21_IMAGE" > /dev/null || die "no image $LT21_IMAGE: run tests/e2e/libtorrent/build.sh"
	LT21_VERSION=$(docker run --rm --pull=never "$LT21_IMAGE" -c 'import libtorrent; print(libtorrent.__version__)')
}

# lt21_start NAME LOG TORRENT STATUS_DIR SAVE_PATH SCRIPT ARG...: run a Python
# script of tests/ in a new container NAME. LT21_DOCKER_PID gets the pid of the
# docker command, a child of this script.
lt21_start() {
	local name=$1 log=$2 torrent=$3 status=$4 save=$5
	shift 5
	UNDO+=("docker rm -f $name > /dev/null 2>&1")
	# The mount exists already, so the bind mount of its parent has it.
	# rslave: an unmount on the host reaches the container too. The paths
	# are those of the host, so that /proc/PID/maps shows them alike.
	docker run --rm --pull=never --name "$name" --network host -e SWARM_IP "${LT21_OPTIONS[@]}" \
		--mount "type=bind,src=$REPO/tests,dst=$REPO/tests,readonly" \
		--mount "type=bind,src=$torrent,dst=$torrent,readonly" \
		--mount "type=bind,src=$status,dst=$status" \
		--mount "type=bind,src=$save,dst=$save,bind-propagation=rslave" \
		"$LT21_IMAGE" "$@" < /dev/null > "$log" 2>&1 &
	LT21_DOCKER_PID=$!
	PIDS+=("$LT21_DOCKER_PID")
}

lt21_has_pid() {
	local pid
	alive "$LT21_DOCKER_PID" || die "the container $1 exited at start"
	pid=$(docker inspect -f '{{.State.Pid}}' "$1" 2> /dev/null) || return 1
	((pid > 0)) || return 1
	LT21_PID=$pid
}

# lt21_wait_pid NAME: set LT21_PID to the host pid of the client itself.
lt21_wait_pid() {
	wait_until "$WAIT_TIMEOUT" "start of the container $1" lt21_has_pid "$1"
	PIDS+=("$LT21_PID")
}
