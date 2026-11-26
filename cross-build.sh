#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Cross-build ehci_orion_sdis.ko for a Debian bookworm "marvell" (armel) kernel
# on an amd64 Linux host.  Nothing is installed and no root is needed: the
# Debian packages (kernel headers, kbuild tools, cross gcc, binutils) are
# downloaded, checked against the signed InRelease -> Packages -> .deb hash
# chain and unpacked with dpkg-deb -x into WORKDIR.
#
# This is the way for kernels that do not come from an installable package
# (for example a kernel flashed into NAS flash), where linux-headers cannot be
# installed on the device itself.
#
# Usage:  ./cross-build.sh WORKDIR        (WORKDIR must not exist or be empty)
#
# Environment (defaults in brackets):
#   KEYRING        Debian archive keyring [/usr/share/keyrings/debian-archive-keyring.gpg]
#   TRUSTED_FPRS   accepted primary key fingerprints for InRelease (space separated)
#                  [bookworm archive key + bookworm stable release key]
#   MIRROR [https://deb.debian.org/debian]  SUITE [bookworm]
#   ABI [6.1.0-50]  FLAVOUR [marvell]  KPKGVER [6.1.176-1]  KBUILD_PKG [linux-kbuild-6.1]
#   GCC_PKGVER [12.2.0-14cross1]  BINUTILS_PKGVER [2.40-2]
#   VERIFY_IMAGE [1]  also fetch linux-image-ABI-FLAVOUR and compare vermagic
#                     with the shipped ehci-orion.ko
#
# Result in WORKDIR/out: ehci_orion_sdis.ko (debug info stripped), SHA256SUMS,
# modinfo.txt, build.log, packages.txt (name version sha256 of every .deb).
set -euo pipefail

KEYRING=${KEYRING:-/usr/share/keyrings/debian-archive-keyring.gpg}
TRUSTED_FPRS=${TRUSTED_FPRS:-"B8B80B5B623EAB6AD8775C45B7C5D7D6350947F8 4D64FEC119C2029067D6E791F8D2585B8783D481"}
MIRROR=${MIRROR:-https://deb.debian.org/debian}
SUITE=${SUITE:-bookworm}
ABI=${ABI:-6.1.0-50}
FLAVOUR=${FLAVOUR:-marvell}
KPKGVER=${KPKGVER:-6.1.176-1}
KBUILD_PKG=${KBUILD_PKG:-linux-kbuild-6.1}
GCC_PKGVER=${GCC_PKGVER:-12.2.0-14cross1}
BINUTILS_PKGVER=${BINUTILS_PKGVER:-2.40-2}
VERIFY_IMAGE=${VERIFY_IMAGE:-1}
TRIPLET=arm-linux-gnueabi
KREL="$ABI-$FLAVOUR"

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo "== $*"; }

[ $# -eq 1 ] || die "usage: $0 WORKDIR"
SRC=$(cd "$(dirname "$0")" && pwd)
W=$1
if [ -e "$W" ]; then
	[ -d "$W" ] && [ -z "$(ls -A "$W")" ] || die "$W exists and is not empty"
fi
mkdir -p "$W"
W=$(cd "$W" && pwd)
[ "$(uname -m)" = x86_64 ] || die "host must be amd64 (x86_64)"
for t in curl gpgv xz dpkg-deb make awk sha256sum; do
	command -v "$t" >/dev/null || die "missing tool: $t"
done
[ -r "$KEYRING" ] || die "keyring not readable: $KEYRING (install debian-archive-keyring or set KEYRING)"

mkdir -p "$W/dl" "$W/meta" "$W/root" "$W/build" "$W/out"
PKGLIST="$W/out/packages.txt"
: > "$PKGLIST"

step "InRelease of $SUITE, signature check"
curl -fsS -o "$W/meta/InRelease" "$MIRROR/dists/$SUITE/InRelease"
# gpgv returns non-zero if any of the signatures uses a key that is not in the
# keyring (newer archive keys); decide on the VALIDSIG lines instead.
gpgv --status-fd 3 --keyring "$KEYRING" --output "$W/meta/Release" \
	"$W/meta/InRelease" 3>"$W/meta/gpgv.status" 2>"$W/meta/gpgv.log" || true
grep -q '^\[GNUPG:\] BADSIG' "$W/meta/gpgv.status" && die "BAD signature on InRelease"
ok=0
for f in $(awk '$2=="VALIDSIG"{print $NF}' "$W/meta/gpgv.status"); do
	for t in $TRUSTED_FPRS; do [ "$f" = "$t" ] && ok=1; done
done
[ $ok = 1 ] || die "no valid signature from a trusted key (see $W/meta/gpgv.status)"
grep -q "^Codename: $SUITE\$" "$W/meta/Release" || die "Release is not for $SUITE"
awk '$2=="VALIDSIG"{print "  valid signature, primary key " $NF}' "$W/meta/gpgv.status"

release_sha() {	# $1 path below dists/SUITE
	awk -v f="$1" '/^SHA256:/{s=1;next} /^[^ ]/{s=0} s && $3==f {print $1}' "$W/meta/Release"
}

get_packages() {	# $1 arch
	local p="main/binary-$1/Packages.xz" sum
	sum=$(release_sha "$p")
	[ -n "$sum" ] || die "$p not in Release"
	curl -fsS -o "$W/meta/Packages-$1.xz" "$MIRROR/dists/$SUITE/$p"
	echo "$sum  $W/meta/Packages-$1.xz" | sha256sum -c --quiet || die "hash mismatch $p"
	xz -dc "$W/meta/Packages-$1.xz" > "$W/meta/Packages-$1"
}

step "Packages lists (amd64, armel)"
get_packages amd64
get_packages armel

field() {	# $1 package  $2 field  $3 Packages file
	awk -v RS= -v FS='\n' -v p="$1" -v f="$2" '
		$1 == "Package: " p { for (i = 1; i <= NF; i++)
			if (index($i, f ": ") == 1) print substr($i, length(f) + 3) }' "$3"
}

fetch() {	# $1 package  $2 Packages arch  $3 wanted version
	local list="$W/meta/Packages-$2" ver fn sum deb
	ver=$(field "$1" Version "$list")
	[ -n "$ver" ] || die "$1 not found in $SUITE/$2"
	[ "$(echo "$ver" | wc -l)" = 1 ] || die "$1: more than one version in $SUITE/$2"
	[ "$ver" = "$3" ] || die "$1: archive has $ver, wanted $3"
	fn=$(field "$1" Filename "$list")
	sum=$(field "$1" SHA256 "$list")
	deb="$W/dl/$(basename "$fn")"
	curl -fsS -o "$deb" "$MIRROR/$fn"
	echo "$sum  $deb" | sha256sum -c --quiet || die "hash mismatch $fn"
	echo "$1 $ver $sum" >> "$PKGLIST"
	echo "  $1 $ver"
}

unpack() {	# $1 package (already fetched)
	dpkg-deb -x "$W/dl/$(basename "$(field "$1" Filename "$W/meta/Packages-$2")")" "$W/root"
}

step "download and check .deb files"
ARMEL_PKGS="linux-headers-$ABI-common linux-headers-$KREL"
AMD64_PKGS="$KBUILD_PKG gcc-12-$TRIPLET cpp-12-$TRIPLET gcc-12-$TRIPLET-base libgcc-12-dev-armel-cross binutils-$TRIPLET libbinutils"
for p in $ARMEL_PKGS; do fetch "$p" armel "$KPKGVER"; done
fetch "$KBUILD_PKG" amd64 "$KPKGVER"
for p in gcc-12-$TRIPLET cpp-12-$TRIPLET gcc-12-$TRIPLET-base libgcc-12-dev-armel-cross; do
	fetch "$p" amd64 "$GCC_PKGVER"
done
fetch "binutils-$TRIPLET" amd64 "$BINUTILS_PKGVER"
fetch libbinutils amd64 "$BINUTILS_PKGVER"	# libsframe.so.0 for the cross libbfd

step "unpack into $W/root (dpkg-deb -x, nothing installed)"
for p in $ARMEL_PKGS; do unpack "$p" armel; done
for p in $AMD64_PKGS; do unpack "$p" amd64; done

KDIR="$W/root/usr/src/linux-headers-$KREL"
[ -f "$KDIR/Makefile" ] || die "headers not found in $KDIR"
[ -f "$KDIR/Module.symvers" ] || die "Module.symvers missing in $KDIR"
# Debian's flavour Makefile includes the -common one by absolute path; point it
# into WORKDIR (only the unpacked copy is changed)
grep -qx "include /usr/src/linux-headers-$ABI-common/Makefile" "$KDIR/Makefile" ||
	die "unexpected $KDIR/Makefile"
sed -i "s|^include /usr/src/|include $W/root/usr/src/|" "$KDIR/Makefile"
export PATH="$W/root/usr/bin:$PATH"
# the cross binutils keep their libbfd/libctf (armel flavour) in usr/lib/x86_64-linux-gnu
export LD_LIBRARY_PATH="$W/root/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
CC="$TRIPLET-gcc-12"

step "host tools runnable"
missing=$( { for b in "$W/root/usr/bin/$CC" "$W/root/usr/bin/$TRIPLET-ld" \
		"$W/root/usr/lib/gcc-cross/$TRIPLET/12/cc1" \
		"$W/root/usr/lib/$KBUILD_PKG/scripts/mod/modpost" \
		"$W/root/usr/lib/$KBUILD_PKG/scripts/basic/fixdep"; do
		[ -e "$b" ] || echo "  missing file: $b"
		ldd "$b" 2>/dev/null | awk '/not found/{print "  " $0}'
	done; } | sort -u)
[ -z "$missing" ] || die "tools not runnable:
$missing"
"$CC" --version | head -1
"$TRIPLET-ld" --version | head -1

step "kernel config"
CFG_CC=$(sed -n 's/^CONFIG_CC_VERSION_TEXT="\(.*\)"$/\1/p' "$KDIR/.config")
echo "  kernel built with: $CFG_CC"
echo "  cross compiler   : $("$CC" --version | head -1)"
for o in CONFIG_MODVERSIONS CONFIG_MODULE_SIG CONFIG_GCC_PLUGINS CONFIG_USB_EHCI_HCD_ORION CONFIG_DYNAMIC_DEBUG; do
	echo "  $(grep -E "^($o=|# $o is not set)" "$KDIR/.config" || echo "$o: not in .config")"
done

step "build (W=1)"
cp "$SRC/ehci_orion_sdis.c" "$SRC/Makefile" "$W/build/"
# fixed paths in __FILE__ and debug info, so that the result does not depend on WORKDIR
KCF="-ffile-prefix-map=$W/build=/usr/src/ehci-orion-sdis -ffile-prefix-map=$W/root="
make -C "$KDIR" M="$W/build" ARCH=arm CROSS_COMPILE="$TRIPLET-" CC="$CC" \
	KCFLAGS="$KCF" W=1 modules > "$W/out/build.log" 2>&1 || { cat "$W/out/build.log"; die "build failed"; }
cat "$W/out/build.log"
# the "compiler differs" note is expected (cross gcc prints its triplet and
# the Debian revision of the cross package); everything else counts
if grep -v -e 'the compiler differs from the one used to build the kernel' \
	-e 'The kernel was built by:' -e 'You are using:' "$W/out/build.log" \
	| grep -qiE 'warning|error'; then
	die "build produced warnings, see $W/out/build.log"
fi

KO="$W/out/ehci_orion_sdis.ko"
"$TRIPLET-objcopy" --strip-debug "$W/build/ehci_orion_sdis.ko" "$KO"

modinfo_of() {	# $1 .ko -> key=value lines of .modinfo
	"$TRIPLET-objcopy" -O binary --only-section=.modinfo "$1" "$W/meta/modinfo.bin"
	tr '\0' '\n' < "$W/meta/modinfo.bin" | sed '/^$/d'
}
modinfo_of "$KO" > "$W/out/modinfo.txt"
cat "$W/out/modinfo.txt"
VERMAGIC=$(sed -n 's/^vermagic=//p' "$W/out/modinfo.txt")
case "$VERMAGIC" in "$KREL "*) ;; *) die "vermagic '$VERMAGIC' does not start with $KREL";; esac
grep -qx 'license=GPL' "$W/out/modinfo.txt" || die "license is not GPL"

if [ "$VERIFY_IMAGE" = 1 ]; then
	step "compare vermagic with ehci-orion.ko from linux-image-$KREL"
	fetch "linux-image-$KREL" armel "$KPKGVER"
	mkdir -p "$W/image"
	dpkg-deb -x "$W/dl/$(basename "$(field "linux-image-$KREL" Filename "$W/meta/Packages-armel")")" "$W/image"
	ORIG=$(find "$W/image/lib/modules" -name 'ehci-orion.ko*' | head -1)
	[ -n "$ORIG" ] || die "ehci-orion.ko not in linux-image-$KREL"
	case "$ORIG" in
	*.xz) xz -dc "$ORIG" > "$W/meta/ehci-orion.ko";;
	*) cp "$ORIG" "$W/meta/ehci-orion.ko";;
	esac
	OV=$(modinfo_of "$W/meta/ehci-orion.ko" | sed -n 's/^vermagic=//p')
	echo "  original: $OV"
	echo "  new     : $VERMAGIC"
	[ "$OV" = "$VERMAGIC" ] || die "vermagic differs from the original module"
	echo "vermagic_original=$OV" >> "$W/out/modinfo.txt"
fi

step "result"
(cd "$W/out" && sha256sum ehci_orion_sdis.ko > SHA256SUMS && cat SHA256SUMS)
echo "OK: $KO"
