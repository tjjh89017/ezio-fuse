#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Writes the license notices of the code that is linked into the given
# binaries: the Go standard library and each module that `go version -m`
# lists. A binary release must carry these notices.
#
# Usage: scripts/third-party-licenses.sh OUT BINARY...
set -euo pipefail

out=${1:?usage: third-party-licenses.sh OUT BINARY...}
shift
(($# > 0)) || { echo "usage: third-party-licenses.sh OUT BINARY..." >&2; exit 2; }

# notice TITLE DIR: append the license files of DIR under one heading.
notice() {
	local title=$1 dir=$2 found=0 file
	printf '%s\n%s\n\n' "$title" "$(printf '=%.0s' $(seq ${#title}))"
	for file in "$dir"/LICENSE* "$dir"/LICENCE* "$dir"/COPYING* "$dir"/NOTICE* "$dir"/PATENTS*; do
		[[ -f $file ]] || continue
		printf -- '--- %s\n\n' "${file##*/}"
		cat "$file"
		printf '\n'
		found=1
	done
	((found)) || { echo "no license file in $dir" >&2; exit 1; }
}

modules=$(for binary in "$@"; do
	# "dep PATH VERSION SUM", or "=> PATH VERSION SUM" for a replacement.
	go version -m "$binary" | awk '$1 == "dep" || $1 == "=>" { print $2 "@" $3 }'
done | sort -u)
toolchains=$(for binary in "$@"; do go version "$binary" | awk '{ print $NF }'; done | sort -u)

{
	printf 'Third-party license notices for the ezio-fuse binaries.\n'
	printf 'ezio-fuse itself is GPL-2.0-or-later; see LICENSE.\n\n'
	notice "Go standard library and runtime ($toolchains)" "$(go env GOROOT)"
	for module in $modules; do
		# Outside the module, so that its go line does not matter here.
		dir=$(cd / && go mod download -json "$module" | sed -n 's/^\t"Dir": "\(.*\)",$/\1/p')
		[[ -n $dir ]] || { echo "no module directory for $module" >&2; exit 1; }
		notice "$module" "$dir"
	done
} > "$out"
echo "wrote $out: Go standard library and $(wc -w <<< "$modules") modules"
