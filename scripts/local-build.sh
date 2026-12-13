#!/bin/bash
# Build the ogvm kernel for the stock kernel in one official CM81xx bundle and
# install it where `ogvm run` looks for it:
#   scripts/local-build.sh BUNDLE.raucb
#   -> $XDG_DATA_HOME/ogvm/kernels/cm8100/<stock release>/zImage
# ogvm's `make kernel BUNDLE=...` runs this. The bundle is verified as in
# scripts/import-config.sh. When this repository already records the bundle's
# stock configuration, the build uses the committed inputs and reproduces the
# published kernel bit for bit; otherwise it builds from the bundle's own
# configuration. An installed kernel is never replaced: instances pin the
# kernel they first booted.
set -euo pipefail

[ $# -eq 1 ] || { echo "usage: $0 BUNDLE.raucb" >&2; exit 2; }
bundle=$1
repo=$(cd "$(dirname "$0")/.." && pwd)
. "$repo/scripts/bundle.sh"
command -v flock >/dev/null || { echo "missing tool: flock" >&2; exit 1; }
data=${XDG_DATA_HOME:-$HOME/.local/share}
mkdir -p "$repo/.cache"
work=$(mktemp -d "$repo/.cache/local.XXXXXX")
trap 'rm -rf "$work"' EXIT

verify_bundle "$bundle" "$work"
release=$bundle_release
if cmp -s "$work/stock.config" "$repo/configs/$release.config"; then
	configs=$repo/configs
else
	echo "Stock $release from firmware $bundle_firmware is not recorded in ogvm-kernels; building from the bundle's configuration"
	configs=$work/configs
	mkdir "$configs"
	cp "$work/stock.config" "$configs/$release.config"
	{
		echo "release=$release"
		echo "upstream_version=$bundle_version"
		echo "upstream_sha256=$(upstream_sha256 "$bundle_version")"
		echo "stock_config_sha256=$(sha256sum <"$work/stock.config" | cut -d' ' -f1)"
	} >"$configs/$release.meta"
fi

# Everything installed is private to the invoking user. Cache directories must
# be the user's own and not writable by others: a kernel that someone else
# could replace before its first boot would be pinned as is.
umask 077
private_dir() {
	local dir=$1
	if [ -L "$dir" ] || { [ -e "$dir" ] && [ ! -d "$dir" ]; }; then
		echo "not a directory: $dir" >&2; exit 1
	fi
	[ -d "$dir" ] || mkdir -m 0700 "$dir"
	[ "$(stat -c %u "$dir")" = "$(id -u)" ] || { echo "not owned by you: $dir" >&2; exit 1; }
	(( (8#$(stat -c %a "$dir")) & 8#022 )) && { echo "writable by group or others: $dir" >&2; exit 1; }
	return 0
}
# The cache is per firmware family: ogvm/kernels/<family>/<release>.
family=cm8100
target="$data/ogvm/kernels/$family/$release"
[ -d "$data" ] || mkdir -p "$data"
private_dir "$data/ogvm"
private_dir "$data/ogvm/kernels"
private_dir "$data/ogvm/kernels/$family"
# Hold a per-release lock from the existence check through publication, so two
# builds (or a build and an `ogvm run` download) cannot overwrite each other.
exec 9>"$target.lock"
flock -n 9 || { echo "another ogvm kernel install for $release is running" >&2; exit 1; }
if [ -e "$target/zImage" ]; then
	echo "ogvm kernel already installed: $target/zImage" >&2
	echo "instances pin the kernel they first booted; remove it explicitly to rebuild" >&2
	exit 1
fi
# ogvm versions before the rename from "lab kernel" cached kernels under
# ogvm/lab-kernels. ogvm run copies such a kernel into ogvm/kernels when it
# needs it, so a build must not shadow it.
legacy="$data/ogvm/lab-kernels/$family/$release/zImage"
if [ -e "$legacy" ] || [ -L "$legacy" ]; then
	echo "an earlier ogvm installed the ogvm kernel for $release: $legacy" >&2
	echo "ogvm run copies it to $target/zImage; instances pin the kernel they first booted, so remove it explicitly to rebuild" >&2
	exit 1
fi

echo "Building the ogvm kernel for stock $release"
OGVM_KERNELS_CONFIGS=$configs "$repo/scripts/container-build.sh" "$release" "$work/out"
private_dir "$target"
cp "$work/out/config" "$target/config"
cp "$work/out/zImage" "$target/zImage.tmp"
# Publish without replacing a kernel that appeared meanwhile (ogvm downloads
# publish the same way).
if ! ln "$target/zImage.tmp" "$target/zImage"; then
	rm -f "$target/zImage.tmp"
	echo "an ogvm kernel for $release was installed during the build; kept it" >&2
	exit 1
fi
rm -f "$target/zImage.tmp"
echo "Installed $target/zImage"
sha256sum "$target/zImage"
