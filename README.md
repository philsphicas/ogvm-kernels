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
- virtual terminals (`VT`) are disabled;
- the memory split is `VMSPLIT_2G_OPT` instead of `VMSPLIT_3G`, and `HIGHPTE`
  is disabled;
- the small patches in [`patches/`](patches) are applied.

The initramfs and the root filesystem come from the signed firmware.

ogvm pins each ogvm kernel, by release URL and SHA256, in its
`internal/assets/assets.txt`. The ogvm image contains these kernels; for an
ogvm that runs without a container, `make assets` in the ogvm repository
installs them. The firmware itself is never here: Opengear bundles are behind a
login and must be downloaded manually.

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
| `scripts/local-build.sh` | Builds the kernel for one bundle; see [Building for one bundle](#building-for-one-bundle). |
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

Patches `0012` to `0018` save work that is slow under emulation, such as TLB
flushes, page faults and process starts. The figures given for them come from a
CM8148-10G VM with firmware 26.11.1 and its 6.18.57 kernel.

Patch `0012` adds the memory split `VMSPLIT_2G_OPT`, which puts the kernel at
0x70000000 and keeps all RAM of a 2 GiB guest mapped. `scripts/build.sh` selects
it and disables `HIGHPTE`. With the stock split only the first 768 MiB stay
mapped. To copy or clear a page above that, or to use a page table there, the
kernel makes a temporary mapping, which costs two TLB page flushes. Those were
86-92% of all TLB page flushes while the VM ran `ogcli` commands and started
programs. A guest can still have up to 3 GiB of RAM, the most that these kernels
can address. The part above 2 GiB is then used through temporary mappings.

The cost is address space: a process has 1,776 MiB instead of 3,056 MiB. The
largest process seen on this VM reserves about 675 MiB. A process that needs
2 GiB, for example in a customer's container, has room for it on the hardware
but not on an ogvm VM.

The split also changes limits that depend on how much memory stays mapped or on
the address space of a process. The kernel slows down programs that write files
faster than the disk can take the data. On the measured 2 GiB VM, its threshold
for file data that is waiting to reach the disk (`nr_dirty_threshold`) rose from
about 125 MiB to about 315 MiB. If a VM is killed instead of shut down, more file
data that was not yet on the disk can therefore be lost. The highest value that
`vm.mmap_rnd_bits` accepts is 15 instead of 16. Its default of 8 stays the same.

Patch `0013` flushes the whole TLB when a range of kernel addresses is larger
than 2 MiB. ARM otherwise flushes such a range page by page on every CPU. When a
BPF program is freed, the range covers the program's pages in the direct map as
well as its vmalloc address, so with `VMSPLIT_2G_OPT` it can span most of the
2 GiB. One boot made six such calls of about 1.6 GiB each.

Patch `0014` lets a forked child inherit the access flag of each page-table
entry that `fork` copies on its own. 32-bit ARM Linux does not use a hardware
access flag, so the next use of an entry that is marked old causes a page fault.
Without this patch every copied entry is marked old, and the child takes such a
fault when it first reads a page that its parent has just used. On 6.18, `fork`
can also copy several entries in one batch. Those are still marked old, and in
these kernels they can only belong to memory that a driver maps.

Patch `0015` makes SquashFS keep 128 metadata blocks in memory instead of 8,
which takes 1 MiB for the firmware's root file system. The VM used about 130
different blocks while it started, so with room for only eight nearly every
metadata read repeated an earlier one: 8,311 of 8,442 until the first SSH
login.

Patch `0016` creates no `uevent` files for drivers, buses and built-in modules,
except for the modules `block`, `configfs` and `fuse`. On every boot the
firmware runs `udevadm trigger`, which requests an event through each `uevent`
file it finds. In a running VM it found 927 files without `0016` and `0017`, and
455 with them. 389 of the 927 belonged to drivers, buses and built-in modules,
and of their events, only those of the three kept modules change anything in
firmware 26.08.2 and 26.11.1. Devices keep their files.

Patch `0017` shows the prompt of `VT` without `EXPERT`, so that
`scripts/build.sh` can disable virtual terminals. The VM has no display, but a
running one had 86 devices that belong to them, and each of these had caused an
event for udev since the start.

The checks of the firmware's udev rules (`0016`) and of its use of virtual
terminals (`0017`) covered firmware 26.08.2 and 26.11.1, but not 25.11.9
(`6.6.84-og`) and 26.11.0 (`6.18.33-og`).

Patch `0018` stops the kernel from starting modprobe once module loading is
disabled, as it is on a CM8100 VM. The start would fail anyway, and the caller
waits for it. The first boot asked for a module 14,662 times, nearly always for
`eth0`: the firmware's UUID library looks up the MAC address of that interface
for every UUID, and a CM8100 names its ports differently.

Patch `0019` makes `cpu_relax()` a YIELD instruction, as on arm64. The kernel
calls it in loops that only wait, for example until another CPU has answered an
IPI. In these kernels it was just a compiler barrier, so to QEMU such a loop
looked like work. That matters when the host has more to run than it has CPUs.
The CPU that is waited for is then often not running, and the loop uses up the
time that the other CPU would need. The TLB flushes that patch `0004` sends to
other CPUs wait like this. YIELD lets QEMU give the host CPU to another thread
when a wait takes long. QEMU needs a change for that. Unchanged, it ignores
YIELD when several virtual CPUs have a thread each, as in ogvm, and the patch
makes no difference.

Each patch header explains why. `0004`, `0007`, `0009` to `0013`, `0015`,
`0017` and `0019` apply to both 6.6 and 6.18. Patches `0001`-`0003` and `0005`
need variants: `of_device_make_bus_id` moved from `drivers/of/platform.c` to
`drivers/of/device.c`, and the surrounding code in `virtio_net.c` and
`virtio_blk.c` changed. Only the context lines differ; the added code is
identical. `0014`, `0016` and `0018` have variants because the code they change
differs slightly between the two series. Each series' variants apply unchanged,
with fuzz 0, to every release of that series here (6.6.84 and 6.6.142; 6.18.33
and 6.18.57).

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
`internal/assets/assets.txt`. At every boot of a CM81xx VM, the running ogvm
takes the last line for the firmware kernel's release. The VM does not keep the
kernel it first booted, so ogvm needs only one line per release.

## Supporting new firmware

1. Download the bundle from the Opengear portal. Never commit it.
2. Run `scripts/import-config.sh CM81xx-<version>-production-signed.raucb`.
   - It verifies the bundle: the pinned signer, the bundle signature
     (`openssl cms -verify`, the OpenSSL check RAUC performs, with the signer
     required to be the pinned certificate), and kernel.img against the signed
     manifest. RAUC is not needed. `ogvm run` makes the same checks when it
     prepares a VM from a bundle.
   - It writes `configs/<release>.config` and `.meta`, recording the firmware
     version and kernel.img digest.
   - If the firmware reuses an already recorded kernel release, its
     configuration must be identical; only the firmware is added to the
     metadata.
3. If the release is a new upstream series, add `patches/<X.Y>/` variants that
   apply with fuzz 0.
4. Build twice and check that the hashes match:
   `scripts/container-build.sh <release> out/a` and `out/b`.
5. Record the hash in `expected.sha256`, which has one line per release.
6. Commit and push, then push a `vN` tag. After CI has published the GitHub
   release, update ogvm's `internal/assets/assets.txt`: add a `kernel` line for
   each new kernel release, and replace the line of each one whose kernel
   changed.

## Building for one bundle

`scripts/local-build.sh BUNDLE.raucb` verifies the bundle and builds in the
same container. It then copies the kernel and its configuration to
`$XDG_DATA_HOME/ogvm/kernels/cm8100/<release>/` (under `~/.local/share` if
`XDG_DATA_HOME` is not set), but never replaces a kernel that is already there.
ogvm does not read this directory: its CM81xx VMs only boot the kernels listed
in `internal/assets/assets.txt` (see [Releases](#releases)).

If the bundle's configuration is already recorded, the result matches
`expected.sha256`. Otherwise the script builds from the bundle's own
configuration; this needs patches for the kernel's series.

Requirements:

- docker or podman;
- OpenSSL, `unsquashfs`, `flock` and curl.

## License

This repository is licensed under the GNU General Public License, version 2
only (GPL-2.0-only); see [COPYING](COPYING). The patches modify Linux and,
like the published kernels, are under the same license. Each release carries
the complete corresponding source of its kernels: the source archive and the
upstream Linux tarballs.
