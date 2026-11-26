#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Remove ehci_orion_sdis (prebuilt or DKMS install), its modprobe.d file, the
# boot check unit and the initramfs hook.  Run as root.
#
# SDIS itself is not cleared: it stays set until the next reboot.
set -euo pipefail
P=$(cd "$(dirname "$0")" && pwd)
# in a package with SHA256SUMS: check it before install-common.sh is used
if [ -f "$P/SHA256SUMS" ]; then
	(cd "$P" && sha256sum -c --quiet SHA256SUMS) || { echo "ABORT: hash check failed" >&2; exit 1; }
	for f in install-common.sh uninstall.sh; do
		sed -n 's/^[0-9a-f]\{64\} [ *]\(\.\/\)\{0,1\}//p' "$P/SHA256SUMS" | grep -qxF "$f" ||
			{ echo "ABORT: $f is not listed in SHA256SUMS" >&2; exit 1; }
	done
fi
. "$P/install-common.sh"
DEST=$R/lib/modules/$KREL/updates/$MODNAME.ko

need_root
echo "ehci_orion_sdis uninstall, kernel $KREL"

step "unload"
if [ -d "$R/sys/module/$MODNAME" ]; then
	rmmod "$MODNAME"
	info "unloaded (SDIS stays set until the next reboot)"
else
	info "not loaded"
fi

step "module files"
if command -v dkms >/dev/null && dkms status -m ehci-orion-sdis 2>/dev/null | grep -q .; then
	for v in $(dkms status -m ehci-orion-sdis | sed -n 's|^ehci-orion-sdis[/,] *\([^,:]*\).*|\1|p' | sort -u); do
		dkms remove -m ehci-orion-sdis -v "$v" --all
		rm -rf "$R/usr/src/ehci-orion-sdis-$v"
		info "dkms ehci-orion-sdis/$v removed"
	done
fi
if [ -e "$DEST" ]; then
	rm -f "$DEST"
	info "$DEST removed"
fi
depmod -a "$KREL"

step "config, boot check"
if [ -e "$CONF" ]; then rm -f "$CONF"; info "$CONF removed"; fi
if [ -e "$UNIT" ]; then
	if command -v systemctl >/dev/null; then
		systemctl disable ehci-orion-sdis-check.service || true
	fi
	rm -f "$UNIT"
	if command -v systemctl >/dev/null; then
		systemctl daemon-reload || info "systemctl daemon-reload failed (ignored)"
	fi
	info "$UNIT removed"
fi
if [ -e "$CHECK" ]; then rm -f "$CHECK"; info "$CHECK removed"; fi

step "initramfs"
if [ -e "$HOOK" ]; then
	rm -f "$HOOK"
	info "$HOOK removed"
	if [ -e "$INITRD" ] && command -v update-initramfs >/dev/null; then
		update-initramfs -u -k "$KREL"
		if initrd_has "/$MODNAME\.ko"; then die "$MODNAME.ko is still in $INITRD"; fi
		info "$INITRD rebuilt without $MODNAME"
	fi
else
	info "no hook installed"
fi

echo
echo "DONE. SDIS stays set until the next reboot; after it, USB_MODE is back to the driver default."
