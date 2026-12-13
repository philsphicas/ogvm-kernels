#!/bin/bash
# Apply the ogvm kernel patches to an unpacked upstream Linux tree:
#   scripts/apply-patches.sh LINUX_SOURCE_DIR UPSTREAM_VERSION
# Patches in patches/all apply to every supported series; patches/<X.Y> holds
# the variants whose context differs between series. They are applied in
# file-name order with fuzz 0, so any drift in upstream context fails loudly.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 LINUX_SOURCE_DIR UPSTREAM_VERSION" >&2; exit 2; }
src=$1 version=$2
repo=$(cd "$(dirname "$0")/.." && pwd)
[[ $version =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]] || { echo "invalid upstream version: $version" >&2; exit 1; }
series=${BASH_REMATCH[1]}
[ -d "$repo/patches/$series" ] || { echo "no ogvm kernel patches for Linux $series" >&2; exit 1; }

mapfile -t patches < <(
	for p in "$repo/patches/all/"*.patch "$repo/patches/$series/"*.patch; do
		printf '%s\t%s\n' "$(basename "$p")" "$p"
	done | LC_ALL=C sort | cut -f2
)
for p in "${patches[@]}"; do
	patch -d "$src" -p1 --fuzz=0 --forward --batch --no-backup-if-mismatch --reject-file=- -s <"$p" ||
		{ echo "patch does not apply cleanly: ${p#"$repo/"}" >&2; exit 1; }
done
