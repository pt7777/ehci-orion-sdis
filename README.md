# ehci-orion-sdis

Kernel module that sets **SDIS** (streaming disable, `USB_MODE[4]`) on the
Marvell Orion EHCI controller of Kirkwood-class SoCs (tested: QNAP TS-412, 88F6281) when
Linux boots via Device Tree. With SDIS=0, a USB 2.0 disk was dropped during
long writes. With SDIS=1, no drops occurred in the runs below.

Version 1.0 (see `CHANGELOG.md`). License: GPL-2.0.

## Hardware

Tested: **QNAP TS-412** (Marvell Kirkwood 88F6281, 256 MB RAM), Debian with
the `marvell` kernel, Device Tree model `QNAP TS419 family`.

Not tested, but with the same SoC family, USB controller and Debian Device
Trees (`kirkwood-ts219-*.dtb`, `kirkwood-ts419-*.dtb`): the other QNAP Kirkwood
models, for example TS-119P+, TS-210, TS-212, TS-212P, TS-219P, TS-219P II,
TS-220, TS-419P and TS-419P II. Check your model with:

```
cat /sys/firmware/devicetree/base/model    # QNAP TS219 family / QNAP TS419 family
```

On these models SDIS is 0 for the same reason (see Cause). Whether the drops
happen there too is not known: on the test device the disk sat behind an
internal USB hub, and the drops may depend on that path, the bridge and the
disk.

The module acts on every controller with the Device Tree compatible
`marvell,orion-ehci` and the driver `orion-ehci` (Armada 3700 and AC5 are
excluded). That includes Kirkwood boards from other vendors (other SoCs such
as 88F6192 or 88F6282), also not tested. Without Device Tree the module does
nothing; on old board files that pass `EHCI_PHY_ORION`, the driver sets SDIS
itself.

## Symptom

All numbers in this section and in the next ones are observations from the
author's own test series on one device and one disk, not general limits.

- QNAP TS-412 (Kirkwood 88F6281, 256 MB RAM), Debian, `ehci-orion` via Device Tree.
  A USB 2.0 disk (bridge `152d:0539`) behind an internal hub (`05e3:0608`).
- During long **writes** the disk dropped off after 6–75 GB in this test series. One WRITE command
  hangs, a port reset follows (seen only with usbmon), and the device is gone. Reads are fine.
- In the kernel log, the write stalls for about 30 s (the SCSI timeout), then
  the disk disconnects and every pending write fails. There is no
  `reset high-speed USB device` line before it. One drop, shortened:

  ```
  usb 1-1.3: USB disconnect, device number 3
  device offline error, dev sde, sector 15226024 op 0x1:(WRITE) flags 0x4000 phys_seg 18 prio class 2
  EXT4-fs warning (device sde1): ext4_end_bio:343: I/O error 17 writing to inode 17039363 starting block 1903403)
  Aborting journal on device sde1-8.
  Buffer I/O error on dev sde1, logical block 0, lost sync page write
  EXT4-fs (sde1): Remounting filesystem read-only
  ```
- Shortly before every drop, EHCI debug output shows many
  `detected DataBufferErr` on bulk OUT transfers (400–1000 per minute), and
  the last one sat in the hanging command. The likely cause is a transmit
  FIFO underrun. The kernel only reports "Data Buffer Error", so this reading
  is a hypothesis.

## Cause

`drivers/usb/host/ehci-orion.c` (v6.1.176) has the erratum fix in
`orion_usb_phy_v1_setup()`:

```c
/*
 * GL# USB-5 Streaming disable REG_USB_MODE[4]=1
 * TBD: This need to be done after each reset!
 * GL# USB-4 Setup USB Host mode
 */
wrl(USB_MODE, USB_MODE_SDIS | USB_MODE_HOST);
```

On Device Tree systems `phy_version` is `EHCI_PHY_NA`, so this function never
runs and `USB_MODE` stays at the hardware default `0x00000003` (host mode,
SDIS=0). The EHCI core rewrites USBMODE after a reset only on TDI silicon
(`tdi_reset()`), and Orion is not TDI.

## Measurements (same disk, same NAS)

6 of 6 runs passed. Runs 1–4 set SDIS by hand (`/dev/mem`), runs 5–6 used this
module after a normal boot:

| Run | SDIS set by | Load | Amount | Speed | DataBufferErr |
|---|---|---|---|---|---|
| 1 | hand | random data, with monitoring | 152 GB | 20 MB/s | 0 |
| 2 | hand | long run, with monitoring | 640 GB | 20 MB/s | 0 |
| 3 | hand | real file, `cp` + `sync` | 152 GB | 19.7 MB/s | 0 |
| 4 | hand | random data, no monitoring | 152 GB | 22.2 MB/s | not measured |
| 5 | module | random data, no monitoring | 152 GB | 22.3 MB/s | not measured |
| 6 | module | real file, `cp` + `sync`, plus 69 min of reading finished copies back (`cmp`) at the same time | 152 GB | 17.6 MB/s overall: 19.6 without reads, 15.4 write + 3.0 read during the reads | 0 |

In run 6 all copies that were read back matched the source, and a full usbmon
capture showed no error status during the writes and reads (the only non-zero
completions came from the SMART query before the run).

Without SDIS, almost every run of this series dropped the disk (for example a
real file copy after 13.4 GB). In this series SDIS cost about 8 % write speed
(24 MB/s without SDIS against 22.2 MB/s in run 4); other disks and loads may differ.

## What the module does

- **Detection:** the bus controller is bound to driver `orion-ehci`, has an
  `of_node` that is compatible with `marvell,orion-ehci` (not
  `marvell,armada-3700-ehci` or `marvell,ac5-ehci`), and its MMIO resource
  reaches `0x1ac`. No fixed address in the code.
- **Register:** `hcd->regs + 0x1a8`, the base of the MMIO window, the same one
  that `wrl()` in `ehci-orion.c` uses. It is **not** `ehci->regs + 0x1a8`,
  because the driver sets `ehci->caps = hcd->regs + 0x100` and the operational
  registers follow it. SDIS is only written when `(USB_MODE & 3) == 3` (host
  mode). The value is read back and logged before and after the write.
- **Main path:** a USB notifier sees `USB_DEVICE_ADD` of the root hub. This
  runs in `register_root_hub()`, after `->reset` and `->start` of the
  controller. SDIS is set before the first downstream device is enumerated:
  `hub_event()` needs the root hub lock, and the probe holds it until the
  notifier returns.
- **Load order:** `/etc/modprobe.d/ehci-orion-sdis.conf` contains
  `softdep ehci_orion pre: ehci_orion_sdis`.
- **Writing only on a bus without devices other than hubs**, so no bulk
  transfer can be running. If the module loads late (by hand, or when
  `ehci_orion` is built in) and a disk is attached, it only warns:
  `SDIS=0 with N active device(s) ...; unmount, then unbind/bind f1050000.ehci`.
- **New devices:** `USB_DEVICE_ADD` of a non-root device reads USB_MODE.
  SDIS=1 only updates `state`. SDIS=0 follows the same rule as above, with one
  warning per transition.
- **Unloading:** only the notifier is removed. **SDIS stays set** (log:
  `SDIS stays set; reboot with enable=0 to clear`). Clearing the bit on a
  running controller could bring the drops back in the middle of a write.
  Setting is done only on an idle bus, and clearing is never done at run time.

Log lines look like this:

```
ehci_orion_sdis: f1050000.ehci: USB_MODE 0x00000003 -> 0x00000013 (rh)
```

### Parameters (`/sys/module/ehci_orion_sdis/parameters/`)

| Name | Access | Meaning |
|---|---|---|
| `enable` | load time, read only | `1` (default) set SDIS; `0` only read it (`state` is still filled) |
| `state` | read | one line per controller: `f1050000.ehci 0x00000013 sdis=1 rh 35s`. The fields are name, last value read, SDIS, source (`rh`, `scan`, `child`, `recheck`) and seconds since boot. A `gone` suffix means the controller was removed. Reading does **not** touch the hardware. |
| `recheck` | write, root | `echo 1 >` reads USB_MODE again under the root hub lock (never writes) and updates `state` |

Up to 4 controllers are tracked.

The warning `SDIS=0 with N active device(s) ...` means SDIS is 0 and was not
written; N counts the devices other than hubs on that bus. `recheck` never
writes, so after `echo 1 > recheck` on a bus with SDIS=0 it prints this
warning even with `0 active device(s)`. That only reports the state; with 0
devices, unbind/bind of the controller (see Limits) sets SDIS through the
main path.

### Boot check

`ehci-orion-sdis-check.service` (oneshot, after `multi-user.target`) runs
`recheck` and logs `logger -p user.warning` if the module is missing, no
controller is found, a controller is `gone`, or SDIS is not 1 while
`enable=1`. On any warning the script exits with 1, so the unit is listed by
`systemctl --failed`; with `enable=1` and SDIS=1, or with `enable=0`, it exits
with 0. This makes a silent fallback visible, for example after a new kernel
was flashed. The script logs only through `logger` (the unit sets
`StandardOutput=null`, so each line appears once in the journal).

```
systemctl --failed
journalctl -t ehci-orion-sdis-check -b
```

## Install

### Kernel from a package with installable headers: DKMS

```
sudo ./install-dkms.sh
```

Needs `dkms`, `make`, `linux-headers-$(uname -r)` and the compiler the kernel
was built with.

**Status: run on the target hardware in a bookworm chroot; installation into
the real root fs not run.** The test device (88F6281) ran a bookworm armel
chroot with `linux-image` and `linux-headers-6.1.0-50-marvell` 6.1.176-1,
`dkms` 3.0.10 and the native `gcc-12 12.2.0-14+deb12u1`. In that chroot,
`install-dkms.sh` and `uninstall.sh` both completed. The checks:

- `dkms status` showed `installed`.
- The vermagic was the same as in `ehci-orion.ko`.
- `modprobe --show-depends ehci_orion` listed `ehci_orion_sdis.ko` first.
- The initramfs check found no `ehci-orion.ko` in the initramfs, so no hook
  was installed.
- `uninstall.sh` removed every installed file.

The module built by DKMS was not loaded. Instead, it was compared with a cross
build that uses the same source path. After stripping debug info, all code and
data sections are byte-identical. Only `.comment` (the compiler version string)
and the build ID differ.

### Kernel from flash, headers not installable: cross build

Some NAS setups run a kernel that was flashed once, together with a newer
userland in which the matching `linux-headers` / `linux-kbuild` packages
cannot be installed. One example is a bookworm 6.1 kernel under a trixie root
fs, where `linux-kbuild-6.1` needs bookworm `libssl3`. For these setups, build
on an amd64 Linux host:

```
./cross-build.sh /path/to/empty/workdir
```

The script downloads the bookworm packages (headers `-common` and `-marvell`,
`linux-kbuild-6.1`, `gcc-12-arm-linux-gnueabi`, binutils). Each file is
checked through the signed `InRelease` → `Packages` → `.deb` SHA256 chain,
unpacked with `dpkg-deb -x` (nothing is installed, no root needed) and used
for the build with `W=1`. The script then compares the vermagic with
`ehci-orion.ko` from the matching `linux-image` package. The result is
`out/ehci_orion_sdis.ko` (debug info stripped) plus `SHA256SUMS`. Two builds
in different directories gave the same hash.

The cross compiler is `12.2.0-14cross1`. The kernel was built with
`gcc-12 12.2.0-14+deb12u1`, whose only change is an AArch64 stack-protector
fix (CVE-2023-4039), so ARMv5 code is the same. The DKMS test above
confirms this: the native `12.2.0-14+deb12u1` build and the cross build
produce the same code.

`out/SHA256SUMS` covers only the `.ko`. Put the package together and list
every file in a new `SHA256SUMS` (run in the repo directory):

```
mkdir pkg
cp -r install-common.sh install-prebuilt.sh uninstall.sh systemd initramfs pkg/
cp /path/to/empty/workdir/out/ehci_orion_sdis.ko pkg/
(cd pkg && sha256sum ehci_orion_sdis.ko install-common.sh install-prebuilt.sh \
	uninstall.sh systemd/* initramfs/* > SHA256SUMS)
```

Copy `pkg/` to the device, then run as root in that directory:

```
./install-prebuilt.sh
```

Before it changes anything, it checks the hashes and that `SHA256SUMS` lists
every file it installs or runs (`ehci_orion_sdis.ko`, `install-common.sh`,
`install-prebuilt.sh`, `uninstall.sh`, `systemd/*`, `initramfs/*`), then the device (compatible
string), `=m` against `modules.builtin`, and that the vermagic equals that of
the running kernel's `ehci_orion`. It then installs to
`/lib/modules/$(uname -r)/updates/`, runs `depmod -a`, and writes the
modprobe.d file and the boot check. It does not run apt.

### initramfs

Both installers check with `lsinitramfs` whether `ehci-orion.ko` is in
`/boot/initrd.img-$(uname -r)`. If it is, they install an initramfs-tools hook
(`/etc/initramfs-tools/hooks/ehci-orion-sdis`) that adds the module and the
softdep, run `update-initramfs -u` and check the result. If the boot loader
reads the initramfs from flash, it still has to be written there. The scripts
never write flash.

### First test

```
modprobe ehci_orion_sdis enable=0      # must load without "disagrees about version of symbol"
cat /sys/module/ehci_orion_sdis/parameters/state
modprobe --show-depends ehci_orion     # ehci_orion_sdis comes before ehci_orion
```

Then reboot and look for the `-> 0x00000013 (rh)` line in `dmesg`. It must come
before the first `new high-speed USB device` line of the disk.

## Undo

```
sudo ./uninstall.sh
```

This removes the module (DKMS or prebuilt), the modprobe.d file, the boot check
and the initramfs hook, and rebuilds the initramfs if the hook was installed.
SDIS stays set until the next reboot. To run once without SDIS, boot with
`options ehci_orion_sdis enable=0` in a modprobe.d file.

## Limits

- Needs `ehci_orion` as a module (`=m`). With `=y`, softdep has no effect and
  only the late scan runs, which writes only while no disk is attached.
- Late loading with a disk attached: warning only, no write. To set SDIS,
  unmount the disk, then `echo f1050000.ehci > /sys/bus/platform/drivers/orion-ehci/unbind`
  and `.../bind`.
- Unbind/bind: each bind gives a new root hub event, so SDIS is set again.
- Suspend/resume is not supported (the tested device has no suspend). After a
  resume with power loss, the controller is reset without a new root hub
  event. The proper fix for that belongs in the driver.
- Booting with the disk already powered on was not tested on hardware (the
  disk was switched on after boot in all tests). The order root hub, then
  child devices is enforced by the USB core; the "First test" section above
  verifies it on your machine.
- Tested only on one QNAP TS-412 (88F6281). AC5 support appears only in kernels after 6.1 and is
  excluded explicitly.
- SDIS may affect isochronous devices (audio/video). Not tested.
- In the late paths (scan, a new hub on a bus without other devices), a device
  that is being enumerated behind another hub at the same moment can see the
  write during its control transfers. Bulk traffic cannot have started yet.

## Compared with `/dev/mem` tools

Setting SDIS from user space needs `iomem=relaxed` permanently in the kernel
command line, because of `CONFIG_IO_STRICT_DEVMEM`. That switches off a kernel
protection and needs a boot loader change. It also comes too late: on the test device the first
device behind the root hub (the internal hub) appeared about 0.4 s after it (dmesg of the boot
tests), and a disk powered on at boot enumerates behind that hub. This module needs neither.

## Upstream

The proper place is `ehci_orion_drv_reset()` after `ehci_setup()`. Whether to
apply it unconditionally or only on known hardware is to be discussed on
linux-usb.
