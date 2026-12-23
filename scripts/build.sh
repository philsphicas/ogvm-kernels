#!/bin/bash
# Build one ogvm kernel reproducibly from committed inputs:
#   scripts/build.sh RELEASE OUTDIR
# Run it through scripts/container-build.sh, which supplies the pinned
# toolchain. Inputs:
#   configs/<release>.config  stock configuration (scripts/import-config.sh)
#   configs/<release>.meta    upstream version and tarball SHA256
#   patches/                  applied by scripts/apply-patches.sh
#   $OGVM_KERNELS_TARBALLS/linux-<version>.tar.xz, checked against the meta
# Outputs OUTDIR/zImage and OUTDIR/config.
#
# The ogvm kernel is upstream Linux at the stock version, configured from the
# stock configuration with every module built in, plus the QEMU virt drivers.
set -euo pipefail
umask 022
export LC_ALL=C TZ=UTC
# Fixed build identity: these are the only host-dependent strings in a kernel
# build, so fixing them makes the zImage a function of the inputs.
export KBUILD_BUILD_TIMESTAMP='2000-01-01 00:00:00 UTC'
export KBUILD_BUILD_USER=ogvm KBUILD_BUILD_HOST=ogvm-kernels KBUILD_BUILD_VERSION=1

[ $# -eq 2 ] || { echo "usage: $0 RELEASE OUTDIR" >&2; exit 2; }
release=$1 out=$2
repo=$(cd "$(dirname "$0")/.." && pwd)
configs=${OGVM_KERNELS_CONFIGS:-$repo/configs}
tarballs=${OGVM_KERNELS_TARBALLS:?set OGVM_KERNELS_TARBALLS to the directory holding linux-<version>.tar.xz}
cross=${CROSS_COMPILE:-arm-linux-gnueabihf-}
[[ $release =~ ^[0-9]+\.[0-9]+\.[0-9]+-og$ ]] || { echo "invalid release: $release" >&2; exit 1; }
meta=$configs/$release.meta
stock=$configs/$release.config
[ -f "$meta" ] && [ -f "$stock" ] || { echo "no committed configuration for $release" >&2; exit 1; }
field() { awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$meta"; }
version=$(field upstream_version)
sha=$(field upstream_sha256)
[ "$(field release)" = "$release" ] && [ "$version-og" = "$release" ] && [[ $sha =~ ^[0-9a-f]{64}$ ]] ||
	{ echo "invalid metadata: $meta" >&2; exit 1; }
[ "$(sha256sum <"$stock" | cut -d' ' -f1)" = "$(field stock_config_sha256)" ] ||
	{ echo "$stock does not match its recorded SHA256" >&2; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/ogvm-kernel.XXXXXX")
trap 'rm -rf "$work"' EXIT
tarball=$tarballs/linux-$version.tar.xz
echo "$sha  $tarball" | sha256sum -c --quiet || { echo "linux-$version.tar.xz does not match its pinned SHA256" >&2; exit 1; }
tar -C "$work" -xf "$tarball"
src=$work/linux-$version
"$repo/scripts/apply-patches.sh" "$src" "$version"

# Build every stock module in: the rootfs modules were built against the stock
# kernel and are never loaded into this one (ogvm boots it with module loading
# disabled), while the stock release name keeps modprobe of built-ins working.
sed 's/=m$/=y/' "$stock" >"$src/.config"
"$src/scripts/config" --file "$src/.config" -d LOCALVERSION_AUTO \
	-e ARCH_VIRT -e ARM_PSCI -e PCI_HOST_GENERIC -e VIRTIO_MENU -e VIRTIO -e VIRTIO_PCI -e VIRTIO_MMIO \
	-e VIRTIO_BLK -e VIRTIO_NET -e VIRTIO_CONSOLE -e HW_RANDOM_VIRTIO -e ARM_AMBA -e SERIAL_AMBA_PL011 \
	-e SERIAL_AMBA_PL011_CONSOLE -e RTC_DRV_PL031 -e ARM_ARCH_TIMER -e TCG_TIS -e MMC_SDHCI_PCI -e GPIO_PL061 \
	--set-val NR_CPUS 8 -d ARM_PAN -d CPU_SW_DOMAIN_PAN -d VT \
	-d VMSPLIT_3G -e VMSPLIT_2G_OPT -d HIGHPTE
make -C "$src" -s ARCH=arm CROSS_COMPILE="$cross" olddefconfig
for option in ARCH_VIRT VIRTIO_MMIO VIRTIO_NET SERIAL_AMBA_PL011_CONSOLE TCG_TIS MMC_SDHCI_PCI MMC_BLOCK; do
	grep -q "^CONFIG_$option=y$" "$src/.config" || { echo "required option CONFIG_$option is unavailable" >&2; exit 1; }
done
for option in CPU_SW_DOMAIN_PAN VT HIGHPTE; do
	! grep -q "^CONFIG_$option=y$" "$src/.config" || { echo "CONFIG_$option could not be disabled" >&2; exit 1; }
done
# VMSPLIT_2G_OPT (patches/all/0012) keeps all RAM of a 2 GiB guest mapped.
grep -q '^CONFIG_PAGE_OFFSET=0x70000000$' "$src/.config" ||
	{ echo "the memory split could not be configured" >&2; exit 1; }
make -C "$src" -s ARCH=arm CROSS_COMPILE="$cross" -j"$(nproc)" zImage
built=$(cat "$src/include/config/kernel.release")
[ "$built" = "$release" ] || { echo "built release $built does not match stock $release" >&2; exit 1; }

mkdir -p "$out"
cp "$src/.config" "$out/config"
cp "$src/arch/arm/boot/zImage" "$out/zImage"
echo "Built $release: $(sha256sum <"$out/zImage" | cut -d' ' -f1)"
