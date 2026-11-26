#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Install ehci_orion_sdis with DKMS, for systems where the kernel headers of
# the running kernel are installable (linux-headers-$(uname -r), dkms, make
# and the compiler the kernel was built with).  Run as root from the source
# directory.
#
# Status: run on the target hardware in a bookworm chroot (see README);
# installation into the real root fs not run.
# Devices with a kernel from flash and no installable headers: use
# cross-build.sh + install-prebuilt.sh instead.
set -euo pipefail
P=$(cd "$(dirname "$0")" && pwd)
. "$P/install-common.sh"
VER=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"$/\1/p' "$P/dkms.conf")
SRCDIR=$R/usr/src/ehci-orion-sdis-$VER

need_root
echo "ehci_orion_sdis install-dkms $VER, kernel $KREL"

step "build requirements"
command -v dkms >/dev/null || die "dkms is not installed"
command -v make >/dev/null || die "make is not installed"
[ -f "$R/lib/modules/$KREL/build/Makefile" ] || die "no headers for $KREL (/lib/modules/$KREL/build)"
cfgcc=$(sed -n 's/^CONFIG_CC_VERSION_TEXT="\(.*\)"$/\1/p' "$R/lib/modules/$KREL/build/.config" 2>/dev/null || true)
info "kernel built with: ${cfgcc:-unknown}"

check_device
check_builtin

step "dkms add/build/install ($SRCDIR)"
mkdir -p "$SRCDIR"
install -m 0644 "$P/ehci_orion_sdis.c" "$P/Makefile" "$P/dkms.conf" "$SRCDIR/"
dkms status -m ehci-orion-sdis -v "$VER" | grep -q . || dkms add -m ehci-orion-sdis -v "$VER"
dkms build -m ehci-orion-sdis -v "$VER" -k "$KREL"
dkms install -m ehci-orion-sdis -v "$VER" -k "$KREL" --force
info "modinfo -n $MODNAME: $(modinfo -n "$MODNAME")"

install_modprobe_conf
install_check_unit "$P"
handle_initramfs "$P"
show_order

echo
echo "DONE. Nothing loaded yet. Test now: modprobe $MODNAME enable=0; cat /sys/module/$MODNAME/parameters/state"
