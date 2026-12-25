# SPDX-License-Identifier: GPL-2.0-or-later
# A libtorrent 2.1 client for transfer.sh and the benchmark (bench.sh). Both
# mount bt.py and the data; the image has only Python and the bindings.
FROM debian:sid

ARG MIN_VERSION=2.1.3

RUN echo 'deb http://deb.debian.org/debian experimental main' \
		> /etc/apt/sources.list.d/experimental.list \
	&& apt-get -o Acquire::Retries=5 update -q \
	&& DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y -q \
		--no-install-recommends python3 python3-libtorrent/experimental \
	&& rm -rf /var/lib/apt/lists/*

# Versions before 2.1.3 have bugs in the pread disk I/O.
RUN dpkg --compare-versions \
		"$(python3 -c 'import libtorrent; print(libtorrent.__version__)')" ge "$MIN_VERSION" \
	&& python3 -c 'import libtorrent; libtorrent.session_params().disk_io_constructor'

ENTRYPOINT ["python3", "-u"]
