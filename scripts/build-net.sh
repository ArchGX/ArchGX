#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# build-net.sh - build the networking parts (GP2.4): WiFi kernel modules for the
# console's stock kernel, wpa_supplicant, and the Dropbear SSH server.
#
# Usage: scripts/build-net.sh <out-dir> <stock-rootfs-dir> <sysroot>
# Sources (directories, set in the environment):
#   KSRC     Rockchip kernel, github.com/rockchip-linux/kernel at $K_COMMIT
#            (the last develop-4.4 commit at 4.4.159 before the Spectre
#            backports; its config matches the stock kernel's)
#   RTL_SRC  github.com/morrownr/8821au-20210708 at $RTL_COMMIT
#   NL_SRC   github.com/openwrt/libnl-tiny at $NL_COMMIT
#   WPA_SRC  wpa_supplicant 2.10, Debian/Ubuntu source package wpa 2.10-21ubuntu0.4
#            unpacked with dpkg-source -x (security fixes applied)
#   DB_SRC   Dropbear 2022.83 (dropbear_2022.83.orig.tar.bz2), unpacked
#   OSSH_SRC OpenSSH 9.6p1 (openssh_9.6p1.orig.tar.gz, sha256 910211c0...), unpacked:
#            only its sftp-server is built (Dropbear runs it for SFTP clients)
#
# Nothing here replaces the kernel: the modules are built for the stock
# 4.4.159 kernel (same vermagic, same config plus cfg80211) and loaded with insmod.
# Result in <out-dir>/net: lib/modules (cfg80211.ko, 8821au.ko), wpa_supplicant,
# wpa_cli, dropbearmulti, sftp-server.
set -eu
[ $# -ge 3 ] || { echo "usage: $0 <out-dir> <stock-rootfs-dir> <sysroot>" >&2; exit 1; }
TOP=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$1/net"; OUT=$(cd "$1/net" && pwd)
ROOTFS=$(cd "$2" && pwd); SYSROOT=$(cd "$3" && pwd)
K_COMMIT=d1dbde442d5981f2af7e9cae3e08fa0a1d5034ee
RTL_COMMIT=1a819991f5b75e64dfcf922b96a6681f367cbba0
NL_COMMIT=40493a655d8caa2ccf5206dde1e733abe2920432

X=arm-linux-gnueabihf-
CC=${X}gcc
ARCH_FLAGS="-mcpu=cortex-a7 -mfpu=neon -mfloat-abi=hard"
UCFLAGS="-O2 $ARCH_FLAGS -D_FILE_OFFSET_BITS=64 -U_TIME_BITS -D_TIME_BITS=32 -U_FORTIFY_SOURCE -fno-stack-protector"
OBJ=$OUT/obj; mkdir -p "$OBJ" "$OUT/lib/modules"
$CC -O2 $ARCH_FLAGS -U_TIME_BITS -D_TIME_BITS=32 -c "$TOP/src/compat/glibc226_shim.c" -o "$OBJ/shim.o"
$CC -O2 $ARCH_FLAGS -c "$TOP/src/compat/initfix.c" -o "$OBJ/initfix.o"
# --wrap=main: the shim runs constructors that glibc 2.26 would otherwise skip
ULDFLAGS="-L$SYSROOT/lib -static-libgcc -no-pie -Wl,--wrap=main -Wl,-rpath-link,$ROOTFS/usr/lib:$ROOTFS/lib $OBJ/shim.o $OBJ/initfix.o"

check() { [ "$(git -C "$1" rev-parse HEAD)" = "$2" ] || { echo "error: $1 is not at $2" >&2; exit 1; }; }

echo "== kernel tree (modules only)"
check "$KSRC" "$K_COMMIT"
KM="make -C $KSRC ARCH=arm CROSS_COMPILE=$X CC=${CC} -j$(nproc)"
cp "$TOP/kernel/stock-4.4.159.config" "$KSRC/.config"
cat "$TOP/kernel/wifi.config" >> "$KSRC/.config"
# GCC 13: the tree's cc-option test for -march=armv7-a fails; dtc needs -fcommon
sed -i 's/^arch-$(CONFIG_CPU_32v7)\t\t=.*/arch-$(CONFIG_CPU_32v7)\t\t=-D__LINUX_ARM_ARCH__=7 -march=armv7-a/' "$KSRC/arch/arm/Makefile"
sed -i 's/^YYLTYPE yylloc;/extern YYLTYPE yylloc;/' "$KSRC/scripts/dtc/dtc-lexer.lex.c_shipped"
$KM olddefconfig > /dev/null
$KM HOSTCFLAGS=-fcommon modules_prepare > "$OBJ/kernel.log" 2>&1
$KM M=net/wireless modules >> "$OBJ/kernel.log" 2>&1
${X}strip --strip-debug -o "$OUT/lib/modules/cfg80211.ko" "$KSRC/net/wireless/cfg80211.ko"

echo "== RTL8821AU/8811AU driver"
check "$RTL_SRC" "$RTL_COMMIT"
make -C "$RTL_SRC" clean > /dev/null 2>&1 || true
make -C "$RTL_SRC" -j"$(nproc)" ARCH=arm CROSS_COMPILE=$X CC=$CC KSRC="$KSRC" KVER=4.4.159 modules > "$OBJ/8821au.log" 2>&1
${X}strip --strip-debug -o "$OUT/lib/modules/8821au.ko" "$RTL_SRC/8821au.ko"
for m in cfg80211 8821au; do
	strings -a "$OUT/lib/modules/$m.ko" | grep -qx 'vermagic=4.4.159 SMP mod_unload ARMv7 p2v8 ' ||
		{ echo "error: $m.ko vermagic does not match the stock kernel" >&2; exit 1; }
done

echo "== libnl-tiny"
check "$NL_SRC" "$NL_COMMIT"
rm -rf "$OBJ/nl"; mkdir -p "$OBJ/nl"
(cd "$OBJ/nl" && cmake -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_C_COMPILER=$CC -DCMAKE_C_FLAGS="$UCFLAGS" "$NL_SRC" > /dev/null &&
	make -j"$(nproc)" nl-tiny-static > /dev/null)

echo "== wpa_supplicant"
cp "$TOP/net/wpa_supplicant.config" "$WPA_SRC/wpa_supplicant/.config"
rm -rf "$WPA_SRC/build"
make -C "$WPA_SRC/wpa_supplicant" clean > /dev/null 2>&1 || true
make -C "$WPA_SRC/wpa_supplicant" -j"$(nproc)" CC=$CC \
	EXTRA_CFLAGS="$UCFLAGS -D_GNU_SOURCE -I$NL_SRC/include -DCONFIG_LIBNL20" \
	LDFLAGS="-L$OBJ/nl $ULDFLAGS" wpa_supplicant wpa_cli > "$OBJ/wpa.log" 2>&1
${X}strip -o "$OUT/wpa_supplicant" "$WPA_SRC/wpa_supplicant/wpa_supplicant"
${X}strip -o "$OUT/wpa_cli" "$WPA_SRC/wpa_supplicant/wpa_cli"

echo "== Dropbear"
(cd "$DB_SRC" && { patch -p1 -N --dry-run < "$TOP/dropbear/0001-archgx-password-file.patch" > /dev/null 2>&1 &&
	patch -p1 -N < "$TOP/dropbear/0001-archgx-password-file.patch" > /dev/null || true; })
mkdir -p "$OBJ/crypt"; ln -sf "$ROOTFS/lib/libcrypt.so.1" "$OBJ/crypt/libcrypt.so"
(cd "$DB_SRC" && make distclean > /dev/null 2>&1 || true
	CC=$CC CFLAGS="$UCFLAGS -DARCHGX_PASSWORD_FILE=\\\"/userdata/archgx/ssh/password\\\"" LDFLAGS="-L$OBJ/crypt $ULDFLAGS" \
		./configure -q --host=arm-linux-gnueabihf --disable-zlib --disable-lastlog --disable-utmp --disable-utmpx \
		--disable-wtmp --disable-wtmpx --disable-pututline --disable-pututxline --disable-syslog --disable-harden > "$OBJ/db-configure.log" 2>&1
	cp "$TOP/dropbear/localoptions.h" localoptions.h
	make -j"$(nproc)" PROGRAMS="dropbear dropbearkey scp" MULTI=1 > "$OBJ/dropbear.log" 2>&1)
${X}strip -o "$OUT/dropbearmulti" "$DB_SRC/dropbearmulti"
echo "== OpenSSH sftp-server"
grep -q 'SSH_VERSION.*"OpenSSH_9.6"' "$OSSH_SRC/version.h" || { echo "error: $OSSH_SRC is not OpenSSH 9.6" >&2; exit 1; }
(cd "$OSSH_SRC" && make distclean > /dev/null 2>&1 || true
	ac_cv_func_openpty=yes CC=$CC CFLAGS="$UCFLAGS" LDFLAGS="$ULDFLAGS" ./configure -q --host=arm-linux-gnueabihf \
		--without-openssl --without-zlib --without-pam --without-selinux --without-kerberos5 --without-libedit \
		--without-security-key-builtin --without-hardening --without-stackprotect --disable-lastlog --disable-utmp \
		--disable-utmpx --disable-wtmp --disable-wtmpx --with-sandbox=no > "$OBJ/ossh-configure.log" 2>&1
	make -j"$(nproc)" sftp-server > "$OBJ/sftp-server.log" 2>&1)
${X}strip -o "$OUT/sftp-server" "$OSSH_SRC/sftp-server"
echo "networking parts ready: $OUT"
