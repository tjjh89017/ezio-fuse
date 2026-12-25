# SPDX-License-Identifier: GPL-2.0-or-later
# A libtorrent 2.1 client for transfer.sh and the benchmark (bench.sh). Both
# mount bt.py and the data; the image has only Python and the bindings.
FROM debian:sid

# build.sh gives the value of LT21_MIN_VERSION in client.sh.
ARG MIN_VERSION

# Debian can have the version in experimental or in sid. apt gives experimental
# priority 1; with the priority of sid, the newest version of both is taken.
RUN : "${MIN_VERSION:?build this image with build.sh}" \
	&& echo 'deb http://deb.debian.org/debian experimental main' \
		> /etc/apt/sources.list.d/experimental.list \
	&& printf 'Package: src:libtorrent-rasterbar\nPin: release a=experimental\nPin-Priority: 500\n' \
		> /etc/apt/preferences.d/libtorrent \
	&& apt-get -o Acquire::Retries=5 update -q \
	&& DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y -q \
		--no-install-recommends python3 python3-libtorrent \
	&& apt-cache policy python3-libtorrent \
	&& rm -rf /var/lib/apt/lists/*

RUN found=$(python3 -c 'import libtorrent; print(libtorrent.__version__)') \
	&& { dpkg --compare-versions "$found" ge "$MIN_VERSION" \
		|| { echo "libtorrent $found is too old, the minimum is $MIN_VERSION"; exit 1; }; } \
	&& python3 -c 'import libtorrent; libtorrent.session_params().disk_io_constructor'

ENTRYPOINT ["python3", "-u"]
