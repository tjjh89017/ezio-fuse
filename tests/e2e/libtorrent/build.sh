#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck source-path=SCRIPTDIR
# Build the image of the libtorrent 2.1 client.
set -euo pipefail

dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=client.sh
source "$dir/client.sh"
# A mirror of Debian can be out of sync for some minutes.
for try in 1 2 3; do
	docker build --pull --build-arg "MIN_VERSION=$LT21_MIN_VERSION" -t "$LT21_IMAGE" "$dir" && exit 0
	echo "image build $try failed"
	((try == 3)) || sleep 30
done
exit 1
