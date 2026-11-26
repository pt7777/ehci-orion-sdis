# SPDX-License-Identifier: GPL-2.0
# Shared by install-prebuilt.sh, install-dkms.sh and uninstall.sh (sourced, not run).
#
# SDIS_ROOT (tests only): prefix for every file path, so that the scripts can be
# dry-run against a fake tree.  Empty on a real system.

R=${SDIS_ROOT:-}
KREL=${SDIS_KREL:-$(uname -r)}
MODNAME=ehci_orion_sdis
CONF=$R/etc/modprobe.d/ehci-orion-sdis.conf
HOOK=$R/etc/initramfs-tools/hooks/ehci-orion-sdis
UNIT=$R/etc/systemd/system/ehci-orion-sdis-check.service
CHECK=$R/usr/local/sbin/ehci-orion-sdis-check
INITRD=$R/boot/initrd.img-$KREL
STAMP=$(date +%Y%m%d-%H%M%S)
if [ -n "$R" ]; then
	echo "TEST MODE: SDIS_ROOT='${SDIS_ROOT:-}' SDIS_KREL='${SDIS_KREL:-}' (not a real install)"
elif [ -n "${SDIS_KREL:-}" ]; then
	echo "NOTE: target kernel $KREL from SDIS_KREL (real install, running kernel $(uname -r))"
fi

die() { echo "ABORT: $*" >&2; exit 1; }
info() { echo "  $*"; }
step() { echo "== $*"; }

need_root() {
	[ -n "$R" ] && return 0
	[ "$(id -u)" = 0 ] || die "run as root"
}

# keep a copy of a file that is about to be replaced with different content
backup_if_differs() {	# $1 existing file  $2 new content file
	if [ -e "$1" ] && ! cmp -s "$1" "$2"; then
		cp -p "$1" "$1.bak-$STAMP"
		info "old $1 saved as $1.bak-$STAMP"
	fi
}

check_device() {
	local found=0 d c
	step "device check (compatible marvell,orion-ehci)"
	for d in "$R"/sys/bus/platform/devices/*; do
		[ -r "$d/of_node/compatible" ] || continue
		c=$(tr '\0' ' ' < "$d/of_node/compatible")
		case " $c" in
		*" marvell,armada-3700-ehci "*|*" marvell,ac5-ehci "*)
			info "$(basename "$d"): $c-> not supported, ignored";;
		*" marvell,orion-ehci "*)
			info "$(basename "$d"): $c"; found=1;;
		esac
	done
	[ $found = 1 ] || die "no marvell,orion-ehci controller on this system"
}

check_builtin() {
	step "ehci_orion: module or built in"
	if grep -q '/ehci-orion\.ko' "$R/lib/modules/$KREL/modules.builtin" 2>/dev/null; then
		echo "WARNING: ehci_orion is built into this kernel (=y). softdep has no effect;"
		echo "         SDIS is only set by the late scan, and only while no disk is attached."
	else
		info "ehci_orion is a module (=m): softdep pre works"
	fi
}

install_modprobe_conf() {
	local t
	step "modprobe.d: $CONF"
	t=$(mktemp)
	echo "softdep ehci_orion pre: $MODNAME" > "$t"
	mkdir -p "$(dirname "$CONF")"
	backup_if_differs "$CONF" "$t"
	install -m 0644 "$t" "$CONF"
	rm -f "$t"
	info "$(cat "$CONF")"
}

install_check_unit() {	# $1 package directory
	step "boot check: $UNIT"
	mkdir -p "$(dirname "$UNIT")" "$(dirname "$CHECK")"
	backup_if_differs "$CHECK" "$1/systemd/ehci-orion-sdis-check"
	install -m 0755 "$1/systemd/ehci-orion-sdis-check" "$CHECK"
	backup_if_differs "$UNIT" "$1/systemd/ehci-orion-sdis-check.service"
	install -m 0644 "$1/systemd/ehci-orion-sdis-check.service" "$UNIT"
	if ! command -v systemctl >/dev/null; then
		info "systemctl not found: unit installed, not enabled (no systemd?)"
		return 0
	fi
	systemctl daemon-reload
	systemctl enable ehci-orion-sdis-check.service
}

initrd_has() {	# $1 pattern
	lsinitramfs "$INITRD" 2>/dev/null | grep -q "$1"
}

handle_initramfs() {	# $1 package directory
	step "initramfs ($INITRD)"
	if ! command -v lsinitramfs >/dev/null || ! command -v update-initramfs >/dev/null; then
		info "initramfs-tools not installed: nothing to do"
		return 0
	fi
	if [ ! -e "$INITRD" ]; then
		info "no $INITRD: nothing to do"
		info "(if the boot loader loads an initramfs from flash, make sure it does not contain ehci-orion.ko)"
		return 0
	fi
	if ! initrd_has '/ehci-orion\.ko'; then
		info "ehci-orion.ko is not in the initramfs: no hook needed (ehci_orion loads from the root fs)"
		return 0
	fi
	info "ehci-orion.ko is in the initramfs: installing hook $HOOK"
	mkdir -p "$(dirname "$HOOK")"
	install -m 0755 "$1/initramfs/ehci-orion-sdis" "$HOOK"
	update-initramfs -u -k "$KREL"
	initrd_has "/$MODNAME\.ko" || die "$MODNAME.ko is not in the new initramfs"
	initrd_has 'modprobe.d/ehci-orion-sdis.conf' || die "ehci-orion-sdis.conf is not in the new initramfs"
	info "initramfs contains $MODNAME.ko and ehci-orion-sdis.conf"
	echo "NOTE: the file $INITRD was updated. If your boot loader reads the initramfs from flash"
	echo "      (flash-kernel), it must be written there too; this script does not write flash."
}

show_order() {
	step "load order (modprobe --show-depends ehci_orion)"
	modprobe --show-depends ehci_orion | sed 's/^/  /'
}
