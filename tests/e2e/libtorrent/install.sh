#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Install python3-libtorrent in the image; the Dockerfile runs this script.
# Debian can have version 2.1 in experimental, in sid or in both.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
pin=/etc/apt/preferences.d/libtorrent

# try_install PACKAGE HOW: false when apt cannot install PACKAGE.
try_install() {
	apt-get -o Acquire::Retries=5 install -y -q --no-install-recommends python3 "$1" || return 1
	echo "python3-libtorrent installed: $2"
	apt-cache policy python3-libtorrent
	rm -rf /var/lib/apt/lists/*
}

echo 'deb http://deb.debian.org/debian experimental main' > /etc/apt/sources.list.d/experimental.list
# Experimental has priority 1 by default. With the priority of sid, apt takes
# the newest version of both suites.
printf 'Package: src:libtorrent-rasterbar\nPin: release a=experimental\nPin-Priority: 500\n' > "$pin"
apt-get -o Acquire::Retries=5 update -q
try_install python3-libtorrent 'the newest version of sid and experimental' && exit 0

# The newest version can need other packages of experimental, which the pin
# does not cover. PACKAGE/SUITE takes such dependencies from the suite too.
rm "$pin"
try_install python3-libtorrent/experimental 'experimental with its dependencies' && exit 0
try_install python3-libtorrent/sid 'sid only' && exit 0
echo 'no suite has an installable python3-libtorrent'
exit 1
