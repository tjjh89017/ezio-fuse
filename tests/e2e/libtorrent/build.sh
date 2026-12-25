#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Build the image of the libtorrent 2.1 client.
set -euo pipefail

image=${LT21_IMAGE:-ezio-fuse-e2e-libtorrent-2.1}
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# A mirror of Debian can be out of sync for some minutes.
for try in 1 2 3; do
	docker build --pull -t "$image" "$dir" && exit 0
	echo "image build $try failed"
	((try == 3)) || sleep 30
done
exit 1
