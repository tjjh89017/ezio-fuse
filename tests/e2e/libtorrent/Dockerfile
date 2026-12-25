# SPDX-License-Identifier: GPL-2.0-or-later
# A libtorrent 2.1 client for transfer.sh and the benchmark (bench.sh). Both
# mount bt.py and the data; the image has only Python and the bindings.
FROM debian:sid

# build.sh gives the value of LT21_MIN_VERSION in client.sh.
ARG MIN_VERSION

COPY install.sh /usr/local/bin/install-libtorrent
RUN : "${MIN_VERSION:?build this image with build.sh}" && install-libtorrent

RUN found=$(python3 -c 'import libtorrent; print(libtorrent.__version__)') \
	&& { dpkg --compare-versions "$found" ge "$MIN_VERSION" \
		|| { echo "libtorrent $found is too old, the minimum is $MIN_VERSION"; exit 1; }; } \
	&& python3 -c 'import libtorrent; libtorrent.session_params().disk_io_constructor'

ENTRYPOINT ["python3", "-u"]
