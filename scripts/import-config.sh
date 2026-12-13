#!/bin/bash
# Maintainer tool: record the stock kernel configuration of official CM81xx
# firmware so CI can build the matching ogvm kernel without the bundle.
#
#   scripts/import-config.sh CM81xx-25.11.9-production-signed.raucb [...]
#
# Each bundle is verified locally (pinned signer, bundle signature, signed kernel digest),
# then the stock kernel's embedded configuration is written to
# configs/<release>.config and its provenance to configs/<release>.meta.
# Bundles stay local: they are behind Opengear's login and must never be
# committed. Several firmware versions may share one kernel release only if
# their stock configurations are identical.
set -euo pipefail
umask 022

[ $# -ge 1 ] || { echo "usage: $0 BUNDLE.raucb..." >&2; exit 2; }
repo=$(cd "$(dirname "$0")/.." && pwd)
. "$repo/scripts/bundle.sh"
mkdir -p "$repo/.cache"
work=$(mktemp -d "$repo/.cache/import.XXXXXX")
trap 'rm -rf "$work"' EXIT

for bundle in "$@"; do
	verify_bundle "$bundle" "$work"
	release=$bundle_release
	config="$repo/configs/$release.config"
	meta="$repo/configs/$release.meta"
	config_sha=$(sha256sum <"$work/stock.config" | cut -d' ' -f1)
	if [ -e "$config" ] && ! cmp -s "$config" "$work/stock.config"; then
		echo "firmware $bundle_firmware has a different stock configuration for $release than $config" >&2
		exit 1
	fi
	upstream=$(upstream_sha256 "$bundle_version")
	firmware="firmware=$bundle_firmware $bundle_kernel_sha256"
	if [ -e "$meta" ]; then
		grep -qx "upstream_sha256=$upstream" "$meta" ||
			{ echo "kernel.org checksum for linux-$bundle_version changed from $meta" >&2; exit 1; }
		existing=$(grep '^firmware=' "$meta" || true)
	else
		existing=
	fi
	cp "$work/stock.config" "$config.tmp"
	mv "$config.tmp" "$config"
	{
		echo "# Written by scripts/import-config.sh from signed CM81xx bundles."
		echo "release=$release"
		echo "upstream_version=$bundle_version"
		echo "upstream_sha256=$upstream"
		echo "stock_config_sha256=$config_sha"
		echo "# firmware=<version> <kernel.img SHA256 from its signed manifest>"
		printf '%s\n%s\n' "$existing" "$firmware" | grep . | sort -u -V
	} >"$meta.tmp"
	mv "$meta.tmp" "$meta"
	echo "Recorded $release from firmware $bundle_firmware"
done
