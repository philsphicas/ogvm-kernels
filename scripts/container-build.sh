#!/bin/bash
# Build one ogvm kernel in the pinned toolchain container:
#   scripts/container-build.sh RELEASE OUTDIR
# Downloads and verifies the kernel.org tarball on the host, then runs
# scripts/build.sh in the container without network access. Set
# OGVM_KERNELS_CONFIGS to build from configurations outside configs/, and
# CONTAINER_RUNTIME to choose docker or podman (default: whichever exists).
# Outputs OUTDIR/zImage, OUTDIR/config and OUTDIR/toolchain.txt, the
# toolchain image's package versions.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 RELEASE OUTDIR" >&2; exit 2; }
release=$1 out=$2
repo=$(cd "$(dirname "$0")/.." && pwd)
configs=$(cd "${OGVM_KERNELS_CONFIGS:-$repo/configs}" && pwd)
[[ $release =~ ^[0-9]+\.[0-9]+\.[0-9]+-og$ ]] || { echo "invalid release: $release" >&2; exit 1; }
meta=$configs/$release.meta
[ -f "$meta" ] || { echo "no configuration for $release in $configs" >&2; exit 1; }
field() { awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$meta"; }
version=$(field upstream_version)
sha=$(field upstream_sha256)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ $sha =~ ^[0-9a-f]{64}$ ]] || { echo "invalid metadata: $meta" >&2; exit 1; }

runtime=${CONTAINER_RUNTIME:-}
if [ -z "$runtime" ]; then
	for candidate in docker podman; do
		command -v "$candidate" >/dev/null && { runtime=$candidate; break; }
	done
fi
[ -n "$runtime" ] && command -v "$runtime" >/dev/null ||
	{ echo "a container runtime (docker or podman) is required to build ogvm kernels" >&2; exit 1; }

cache=$repo/.cache
tarballs=$cache/tarballs
mkdir -p "$tarballs"
tarball=$tarballs/linux-$version.tar.xz
if ! echo "$sha  $tarball" | sha256sum -c --quiet 2>/dev/null; then
	echo "Downloading linux-$version.tar.xz"
	curl -fsSL --proto '=https' -o "$tarball.part" "https://cdn.kernel.org/pub/linux/kernel/v${version%%.*}.x/linux-$version.tar.xz"
	echo "$sha  $tarball.part" | sha256sum -c --quiet || { rm -f "$tarball.part"; echo "linux-$version.tar.xz does not match its pinned SHA256" >&2; exit 1; }
	mv "$tarball.part" "$tarball"
fi

image=$("$runtime" build -q "$repo/toolchain")
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d "$cache/work.XXXXXX")
trap 'rm -rf "$work"' EXIT
userns=()
[ "$(basename "$runtime")" = podman ] && userns=(--userns=keep-id)
"$runtime" run --rm --network=none --user "$(id -u):$(id -g)" "${userns[@]}" \
	-v "$repo:/src:ro" -v "$configs:/configs:ro" -v "$tarballs:/tarballs:ro" -v "$work:/work" -v "$out:/out" \
	-e HOME=/work -e TMPDIR=/work -e OGVM_KERNELS_CONFIGS=/configs -e OGVM_KERNELS_TARBALLS=/tarballs \
	"$image" nice -n "${OGVM_KERNELS_NICE:-10}" /src/scripts/build.sh "$release" /out
# Record the toolchain's exact package versions next to the kernel.
"$runtime" run --rm --network=none "$image" cat /etc/ogvm-kernels-toolchain.txt >"$out/toolchain.txt"
