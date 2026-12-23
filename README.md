# ogvm-kernels

Prebuilt **CM8100 ogvm kernels** for ogvm.

The signed stock CM81xx kernel only supports Marvell Armada hardware, which
QEMU does not model. ogvm therefore boots a CM8100 VM with the *ogvm kernel*: upstream
Linux at the stock kernel's version, configured from the stock kernel's own
configuration, plus the following changes:

- every module is built in;
- the QEMU `virt` drivers are added;
- `NR_CPUS=8`;
- `ARM_PAN` is disabled;
- the small patches in [`patches/`](patches) are applied.

Everything else, including the stock initramfs and root filesystem, is the
signed firmware.

ogvm pins each kernel it uses, by release URL and SHA256, in its
`internal/assets/assets.txt`, and installs them into its asset store. The
firmware itself is never here: Opengear bundles are behind a login and must be
downloaded manually.

| Stock kernel  | Firmware   | Upstream tarball        |
|---------------|------------|-------------------------|
| `6.6.84-og`   | 25.11.9    | `linux-6.6.84.tar.xz`   |
| `6.6.142-og`  | 26.08.2    | `linux-6.6.142.tar.xz`  |
| `6.18.33-og`  | 26.11.0    | `linux-6.18.33.tar.xz`  |
| `6.18.57-og`  | 26.11.1    | `linux-6.18.57.tar.xz`  |

## Layout

| Path | Contents |
|------|----------|
| `configs/<release>.config` | Stock kernel configuration, extracted from a signed bundle. |
| `configs/<release>.meta` | Upstream version and tarball SHA256, plus the firmware versions and kernel.img digests the configuration came from. |
| `patches/all/`, `patches/<X.Y>/` | ogvm kernel patches. They apply in file-name order with fuzz 0. |
| `scripts/build.sh` | Builds one release from the committed inputs. It runs inside the container. |
| `scripts/container-build.sh` | Fetches and verifies the tarball, then runs `build.sh` in the pinned toolchain container with no network. |
| `scripts/import-config.sh` | Maintainer tool: verifies bundles and records their configurations. |
| `scripts/local-build.sh` | Builds and installs the kernel for a bundle. ogvm's `make kernel` runs it. |
| `scripts/test-bundle.sh` | Checks bundle verification against a real CM81xx bundle: it must verify, and a changed payload byte, a SquashFS beyond the signed payload, a truncated copy and a wrong signer pin must each be rejected. |
| `toolchain/Dockerfile` | The pinned toolchain. |
| `expected.sha256` | The zImage each release must reproduce. CI fails on any difference. |
| `COPYING` | GPL-2.0, the license of everything here. |

## Patches

The first four patches are a conversion of ogvm's former `lab-kernel/patch.sh`
awk edits:

- `ogvm,bus-id` lets the device tree name a platform device.
- `ogvm,phys-port-name` lets a virtio NIC present itself as a DSA switch port.
- `ogvm,disk-name` lets the device tree name a virtio disk, such as `mmcblk0`.
- TLB maintenance uses IPIs instead of broadcast operations.

The conversion is exact. Applying `patch.sh` and applying these patches to the
same 6.6.84 and 6.18.33 trees gives identical results (`diff -r` is empty).

A fifth patch (`0005`, since v2) lets a virtio NIC present itself as the
CM8100's `mvneta` copper ports (`net3`/`net4`), whose link speeds the firmware
derives from the driver name and ethtool's link modes:

- `ogvm,driver-name` sets the driver name that ethtool, and so udev's
  `ID_NET_DRIVER`, reports.
- `ogvm,copper-phy` reports a twisted-pair port with 10/100 Mb/s half and full
  duplex, 1000 Mb/s full duplex and autonegotiation, as the hardware's ports
  do, and accepts the ethtool settings the firmware applies for each
  `link_speed`. Only the reported settings change; traffic is not limited.

These are ethtool operations only; the data path is unchanged.

Patch `0006` (6.18 only) makes the 8250 PCI helper reuse the Exar card's
BAR mapping instead of mapping it again and triggering a warning per UART.
The 6.6 Exar driver already uses the probe's mapping directly.

Patch `0007` allocates shared vmalloc page tables at boot on non-LPAE ARM
`virt` builds with SMP and `VMAP_STACK`. An address-space switch can then keep
using the outgoing task's stack without waiting for a new page-directory entry.
Without the patch, a CPU can lose access to the stack it is using if the host
pauses another virtual CPU just after that one has created a page table for new
stacks. Stack guard pages stay unmapped. On the tested 2 GiB CM8148-10G VM, the
tables for the 240 MiB vmalloc area use 480 KiB of RAM.

Patch `0008` (6.18 only) flushes only the local TLB when a page fault adds
permission to an existing page-table entry, for example when a process writes
to a page that a forked child no longer shares. The entry still maps the same
page, so a CPU that holds the old one can take extra write faults, but cannot
reach a wrong page or gain access. Those faults stop once the kernel finds the
entry already correct and does its usual cross-CPU flush. Removing a mapping or
a permission still does that flush. Kernel code that stores to user memory with
page faults disabled gets an error instead and has to retry, as the futex code
does. Configurations with `UACCESS_WITH_MEMCPY`, `HUGETLB_PAGE` or `BPF_EVENTS`
keep the generic code. Only the two 6.18 configurations here have been checked,
and neither enables any of those options. Read the patch header before building
a different one with `scripts/local-build.sh`.

Patch `0009` closes a gap that patch `0004` opens. With IPIs, a TLB flush for a
process reaches only the CPUs in that process's CPU mask, and a CPU could run a
process without being in its mask. A process needs a fresh ASID, the number that
marks its TLB entries, when its old one has gone to another process, and the CPU
that assigns the fresh number clears the mask. If two threads of the process
started on two CPUs at that moment, this could remove the other CPU from the
mask. That CPU then got none of the process's flushes until its next context
switch, and could go on using a page that had been unmapped, replaced or
write-protected. The patch puts such a CPU back into the mask, and adds the
ordering that this needs between the mask, the ASID and the page tables. The
stock kernels are not affected, because their TLB maintenance is broadcast to
every CPU.

Patch `0010` removes a hang of the whole guest that patch `0004` made possible.
`kmap()` lets the kernel reach a page of RAM that it doesn't map directly. Its
table has 512 entries. When they are used up, it flushes the table from every
CPU's TLB while it holds a lock, and ARM takes that lock with interrupts off. If
another CPU was waiting for the lock at that moment, it could not answer the
IPI, and the two CPUs waited for each other forever. The patch takes the lock
with interrupts on, as Linux already does for ARMv6, where TLB flushes use IPIs
as well. The 6.6 kernels use `kmap()` when a process reads the memory of another
one through `/proc` or ptrace, for example its command line for `ps`. In the
6.18 kernels only some drivers still use it.

Patch `0011` completes the TLB flush that belongs to the kernel's protection of
its own memory. At the end of booting, one CPU makes the kernel's code read-only
and its data non-executable. With patch `0004`, the TLB flush for this reached
only that CPU, and another one could use the old permissions until it switched
to another process. The patch broadcasts this flush, which runs twice per boot.

Each patch header explains why. `0004`, `0007` and `0009` to `0011` apply to
both 6.6 and 6.18. Patches `0001`-`0003` and `0005` need variants:
`of_device_make_bus_id` moved from `drivers/of/platform.c` to
`drivers/of/device.c`, and the surrounding code in `virtio_net.c` and
`virtio_blk.c` changed. Only the context lines differ; the added code is
identical. Each series' variants apply unchanged, with fuzz 0, to every release
of that series here (6.6.84 and 6.6.142; 6.18.33 and 6.18.57).

## Reproducible builds

A zImage is a function of the committed inputs only. Inputs:

- The kernel.org tarball, checked against `upstream_sha256` in the metadata.
- The patches and the stock configuration.
- The toolchain:
  - an Ubuntu 24.04 base image pinned by digest;
  - all packages from one dated `snapshot.ubuntu.com` snapshot, including
    `arm-linux-gnueabihf-gcc` 13.3.0 and its GCC plugin headers. The image
    records the package versions in `/etc/ogvm-kernels-toolchain.txt`.

Fixed settings:

- `KBUILD_BUILD_TIMESTAMP`, `KBUILD_BUILD_USER`, `KBUILD_BUILD_HOST` and
  `KBUILD_BUILD_VERSION`;
- `LC_ALL=C`, `TZ=UTC` and `umask 022`.

The stock configurations enable no module signing, randomized structure layout
or latent-entropy plugin, so nothing random is built in. Two independent local
builds of each release, with a cold toolchain image rebuilt from scratch for
the second, produced byte-identical zImages. CI then checks every build against
`expected.sha256`.

```bash
scripts/container-build.sh 6.18.33-og out/6.18.33-og   # needs docker or podman
sha256sum out/6.18.33-og/zImage                        # matches expected.sha256
```

## Releases

CI (`.github/workflows/build.yml`) builds every release in `configs/` on each
push. Pushing a `v*` tag publishes a GitHub release with these assets:

- `cm8100-<release>.zImage` and `cm8100-<release>.config` (the final kernel
  configuration);
- `SHA256SUMS`;
- the corresponding source:
  - `ogvm-kernels-<tag>-source.tar.gz`: patches, configurations, build scripts
    and toolchain definition;
  - `linux-<version>.tar.xz`: each upstream tarball, checked against
    `upstream_sha256` in `configs/*.meta`;
  - `toolchain-packages.txt`: the exact Ubuntu package versions of the
    toolchain image that built the kernels.

ogvm pins each kernel as a `kernel RELEASE URL SHA256` line in
`internal/assets/assets.txt`. A VM pins the kernel it first boots for each
release, so ogvm keeps the lines of kernels VMs may have pinned; new pins take
the last line for the release.

## Supporting new firmware

1. Download the bundle from the Opengear portal. Never commit it.
2. Run `scripts/import-config.sh CM81xx-<version>-production-signed.raucb`.
   - It verifies the bundle the way `ogvm create` does: the pinned signer,
     the bundle signature (`openssl cms -verify`, the OpenSSL check RAUC
     performs, with the signer required to be the pinned certificate), and
     kernel.img against the signed manifest. RAUC is not needed.
   - It writes `configs/<release>.config` and `.meta`, recording the firmware
     version and kernel.img digest.
   - If the firmware reuses an already recorded kernel release, its
     configuration must be identical; only the firmware is added to the
     metadata.
3. If the release is a new upstream series, add `patches/<X.Y>/` variants that
   apply with fuzz 0.
4. Build twice and check that the hashes match:
   `scripts/container-build.sh <release> out/a` and `out/b`.
5. Add the hash to `expected.sha256`.
6. Commit, push, tag `vN`, then add a `kernel` line for each new release to
   ogvm's `internal/assets/assets.txt`, keeping the existing lines.

## Building for one bundle

`scripts/local-build.sh BUNDLE.raucb` verifies the bundle and builds in the
same container. It then installs the kernel into ogvm's cache,
`$XDG_DATA_HOME/ogvm/kernels/cm8100/<release>/`, but never replaces an
installed kernel.

If the bundle's configuration is already recorded, the result is bit-identical
to the published kernel. Otherwise the script builds from the bundle's own
configuration; this needs patches for the kernel's series.

ogvm's `make kernel BUNDLE=...` runs this script from a checkout of the
commit that ogvm pins, or from `OGVM_KERNELS_DIR`.

Requirements:

- docker or podman;
- OpenSSL, `unsquashfs`, `flock` and curl.

## License

This repository is licensed under the GNU General Public License, version 2
only (GPL-2.0-only); see [COPYING](COPYING). The patches modify Linux and,
like the published kernels, are under the same license. Each release carries
the complete corresponding source of its kernels: the source archive and the
upstream Linux tarballs.
