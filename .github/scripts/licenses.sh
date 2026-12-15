#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Writes one license file for ezio-fuse binaries: LICENSE of ezio-fuse first,
# then the name, version and full license text of the Go standard library and
# of each module that `go version -m` lists as linked. A binary release must
# carry these notices. Fails when a linked module has no license file.
#
# Usage: .github/scripts/licenses.sh OUT BINARY...
set -euo pipefail

out=${1:?usage: licenses.sh OUT BINARY...}
shift
(($# > 0)) || { echo "usage: licenses.sh OUT BINARY..." >&2; exit 2; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# section NAME VERSION DIR: the license files of DIR under one heading.
section() {
	local title="$1 $2" dir=$3 found=0 file
	printf '\n%s\n%s\n\n' "$title" "$(printf '=%.0s' $(seq ${#title}))"
	for file in "$dir"/LICENSE* "$dir"/LICENCE* "$dir"/COPYING* "$dir"/NOTICE* "$dir"/PATENTS*; do
		[[ -f $file ]] || continue
		printf -- '--- %s\n\n' "${file##*/}"
		cat "$file"
		found=1
	done
	((found)) || { echo "licenses.sh: no license file for $1 in $dir" >&2; exit 1; }
}

modules=$(for binary in "$@"; do
	# "dep PATH VERSION SUM", or "=> PATH VERSION SUM" for a replacement.
	go version -m "$binary" | awk '$1 == "dep" || $1 == "=>" { print $2 " " $3 }'
done | sort -u)
toolchains=$(for binary in "$@"; do go version "$binary" | awk '{ print $NF }'; done | sort -u | paste -sd ' ')

{
	printf 'ezio-fuse\n=========\n\n'
	cat "$root/LICENSE"
	section "Go standard library" "$toolchains" "$(go env GOROOT)"
	while read -r path version; do
		[[ -n $path ]] || continue
		# Outside the module, so that its go line does not matter here.
		dir=$(cd / && go mod download -json "$path@$version" | sed -n 's/^\t"Dir": "\(.*\)",$/\1/p')
		[[ -n $dir ]] || { echo "licenses.sh: no module directory for $path@$version" >&2; exit 1; }
		section "$path" "$version" "$dir"
	done <<< "$modules"
} > "$out"
echo "wrote $out: ezio-fuse, the Go standard library and $(grep -c . <<< "$modules") modules"
