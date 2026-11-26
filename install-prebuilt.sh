#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Install a prebuilt ehci_orion_sdis.ko (from cross-build.sh) on the device.
# No apt, no compiler, no kernel headers.  Run as root from the package
# directory that holds ehci_orion_sdis.ko, SHA256SUMS and the other files.
#
#   ./install-prebuilt.sh
#
# It does not load the module; that happens at the next boot (softdep) or by
# hand with "modprobe ehci_orion_sdis".
set -euo pipefail
P=$(cd "$(dirname "$0")" && pwd)
# hashes first, before any other file of the package is used
echo "== package hashes ($P/SHA256SUMS)"
[ -f "$P/SHA256SUMS" ] || { echo "ABORT: SHA256SUMS missing" >&2; exit 1; }
(cd "$P" && sha256sum -c --quiet SHA256SUMS) || { echo "ABORT: hash check failed" >&2; exit 1; }
# every file that is installed or run as root must be listed
for f in ehci_orion_sdis.ko install-common.sh install-prebuilt.sh uninstall.sh \
	 systemd/ehci-orion-sdis-check systemd/ehci-orion-sdis-check.service \
	 initramfs/ehci-orion-sdis; do
	sed -n 's/^[0-9a-f]\{64\} [ *]\(\.\/\)\{0,1\}//p' "$P/SHA256SUMS" | grep -qxF "$f" ||
		{ echo "ABORT: $f is not listed in SHA256SUMS" >&2; exit 1; }
done
echo "  all files OK"
. "$P/install-common.sh"
KO=$P/$MODNAME.ko
DEST=$R/lib/modules/$KREL/updates/$MODNAME.ko

need_root
echo "ehci_orion_sdis install-prebuilt, kernel $KREL"

check_device
check_builtin

step "vermagic"
want=$(modinfo -F vermagic ehci_orion) || die "modinfo ehci_orion failed"
have=$(modinfo -F vermagic "$KO") || die "modinfo $KO failed"
info "running kernel (ehci_orion): $want"
info "package ($MODNAME.ko)       : $have"
[ "$have" = "$want" ] || die "vermagic differs: this .ko is not built for kernel $KREL"
case "$have" in "$KREL "*) ;; *) die "vermagic does not name $KREL";; esac

step "module file: $DEST"
mkdir -p "$(dirname "$DEST")"
backup_if_differs "$DEST" "$KO"
install -m 0644 "$KO" "$DEST"
depmod -a "$KREL"
info "modinfo -n $MODNAME: $(modinfo -n "$MODNAME")"

install_modprobe_conf
install_check_unit "$P"
handle_initramfs "$P"
show_order

echo
echo "DONE. Nothing loaded yet. Test now: modprobe $MODNAME enable=0; cat /sys/module/$MODNAME/parameters/state"
echo "      SDIS is set at the next boot (ehci_orion loads after $MODNAME)."
