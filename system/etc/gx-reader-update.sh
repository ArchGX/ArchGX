#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# gx-reader-update - update the GX Reader board's firmware from the console
# Part of ArchGX (https://github.com/ArchGX/ArchGX)
#
# The board's firmware (1.1.0 and newer) restarts into the RP2350's own UF2
# loader when asked (gx-cart bootsel). The loader is in the chip's ROM and
# shows up as a small USB drive: copying a .uf2 file onto it flashes the board,
# which then restarts as the cart reader. Nothing on the console is changed.
#
#   gx-reader-update                 newest file for this board in reader-fw/, asks first
#   gx-reader-update FILE.uf2        that file, asks first
#   gx-reader-update -y [FILE]       no question (scripts, ArchGX's own screens)
#   gx-reader-update check FILE      "ok <rev> <version>" or "error <reason>"
#   gx-reader-update list            "<version> <file>" for this board, newest first
#   gx-reader-update recover [A|B|FILE]  the board is stuck in its loader: flash it again
#
# Files: reader-fw/ on the SD card (WinSCP, or a USB stick's ArchGX/reader-fw/).
# A file is for Rev A or Rev B by its name (gxreader_a / gxreader_b, as the
# firmware build names them); its version is read from inside the file.
# Lines for ArchGX's screens: "step <pct> <text>", "done <version>",
# "error <text>". Log: logs/reader-update.log.

ROM=${ROM:-/userdata/rom}
FW_DIR=${FW_DIR:-$ROM/reader-fw}
LOGD=${LOGD:-$ROM/logs}
RLOG=$LOGD/reader-update.log
BOARD_FILE=${BOARD_FILE:-/userdata/reader-board}   # "<rev> <usb port> <fw>": the last board seen
SYS=${SYS:-/sys}
DEV=${DEV:-/dev}
GX_CART=${GX_CART:-/usr/bin/gx-cart}
MNT=${MNT:-/tmp/gx/rp2350}
WAIT=${WAIT:-1}                                     # seconds per wait step (tests: 0)

say() { echo "$*"; [ -d "$LOGD" ] && echo "$(date '+%F %T') $*" >> "$RLOG"; }
fail() { say "error $*"; sync; exit 1; }
nap() { [ "$WAIT" = 0 ] && sleep 0.05 || sleep "$WAIT"; }

# --- the file ----------------------------------------------------------------
# rev from the name: gxreader_a.uf2, gxreader-revb-1.4.2.uf2, ...
rev_of_name() {
	case "$(basename "$1" | tr 'A-Z' 'a-z')" in
	*reader_a*|*reader-a*|*rev_a*|*reva*|*rev-a*) echo A ;;
	*reader_b*|*reader-b*|*rev_b*|*revb*|*rev-b*) echo B ;;
	esac
}
# "ok <rev> <version>": a UF2 for the RP2350 (ARM), 512-byte blocks, intact
uf2_check() {
	f=$1
	[ -f "$f" ] || { echo "error file not found"; return 1; }
	n=$(stat -c %s "$f")
	[ "$n" -ge 1024 ] && [ $((n % 512)) = 0 ] || { echo "error not a UF2 file (size $n)"; return 1; }
	[ "$n" -le 4194304 ] || { echo "error too big for the board ($n bytes)"; return 1; }
	r=$(rev_of_name "$f")
	[ -n "$r" ] || { echo "error the name doesn't say Rev A or Rev B (gxreader_a / gxreader_b)"; return 1; }
	# every block: both start magics, end magic; count the RP2350 ARM blocks (family e48bff59)
	res=$(xxd -p -c 512 "$f" | awk '
		{ if (substr($0,1,16) != "5546320a57515d9e" || substr($0,1017,8) != "306fb10a") { bad++; next }
		  fam = substr($0,57,8); if (fam == "59ff8be4") arm++; else if (fam != "57ff8be4") other++ }
		END { printf "%d %d %d\n", bad, arm, other }')
	set -- $res
	[ "$1" = 0 ] || { echo "error damaged file ($1 bad blocks)"; return 1; }
	[ "$3" = 0 ] && [ "$2" -gt 0 ] || { echo "error not firmware for the RP2350 (wrong chip family)"; return 1; }
	# the data of every block, joined (as hex), holds the version string
	# ("1.4.2-p2.4") and the build name (gxreader_a / gxreader_b)
	set -- $(xxd -p -c 512 "$f" | awk '
		function aligned(s, re,   off, t) { off = 0; t = s
			while (match(t, re)) { if ((off + RSTART) % 2 == 1) { M = off + RSTART; L = RLENGTH; return 1 }
				off += RSTART; t = substr(t, RSTART + 1) } return 0 }
		function txt(h,   i, o) { o = ""; for (i = 1; i < length(h); i += 2) o = o sprintf("%c", H[substr(h, i, 2)]); return o }
		BEGIN { for (i = 32; i < 127; i++) H[sprintf("%02x", i)] = i }
		{ d = d substr($0, 65, 512) }
		END { v = "-"; b = "-"
			if (aligned(d, "(3[0-9]){1,2}2e(3[0-9]){1,2}2e(3[0-9]){1,3}2d70(3[0-9]|2e)+")) v = txt(substr(d, M, L))
			if (aligned(d, "67787265616465725f6[12]")) b = txt(substr(d, M, L))
			print v, b }')
	v=$1; b=$2; [ "$v" = - ] && v=""; [ "$b" = - ] && b=""
	[ -n "$v" ] || { echo "error no GX Reader version inside (is it reader firmware?)"; return 1; }
	if [ -n "$b" ] && [ "$b" != "gxreader_$(echo $r | tr AB ab)" ]; then
		echo "error the file is named Rev $r but was built for Rev $(echo ${b#gxreader_} | tr ab AB)"; return 1
	fi
	echo "ok $r $v"
}
# 1 if version $1 is newer than $2 (numbers before "-p")
newer() {
	awk -v a="${1%%-*}" -v b="${2%%-*}" 'BEGIN { split(a, x, "."); split(b, y, ".");
		for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 1 }'
}
# "<version> <file>" for rev $1, newest first
fw_list() {
	for f in "$FW_DIR"/*.uf2 "$FW_DIR"/*.UF2; do
		[ -f "$f" ] || continue
		set -- $(uf2_check "$f" 2>/dev/null)
		[ "$1" = ok ] && [ "$2" = "$want" ] && echo "$3 $f"
	done | awk '{ split($1, v, /[.-]/); printf "%05d%05d%05d %s\n", v[1], v[2], v[3], $0 }' | sort -r | cut -d' ' -f2-
}

# --- the USB side --------------------------------------------------------------
# sysfs device name (e.g. 1-1) of the first device with id $1:$2
usb_find() {
	for d in "$SYS"/bus/usb/devices/*; do
		[ "$(cat "$d/idVendor" 2>/dev/null)" = "$1" ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = "$2" ] && { basename "$d"; return; }
	done
}
# true when USB device $1 is the RP2350 loader (2e8a:000f). Right after the
# restart command the reader (2e25:988c, which has its own cart drive) can
# still be on that port for a second or two: never take its drive
is_loader() {
	[ "$(cat "$SYS/bus/usb/devices/$1/idVendor" 2>/dev/null)" = 2e8a ] &&
	[ "$(cat "$SYS/bus/usb/devices/$1/idProduct" 2>/dev/null)" = 000f ]
}
# block device (sdX1 or sdX) of the loader's drive on USB device $1
loader_disk() {
	d=$SYS/bus/usb/devices/$1
	for b in "$d"/"$1":*/host*/target*/*/block/*; do
		[ -d "$b" ] || continue
		b=$(basename "$b")
		if [ -d "$SYS/block/$b/${b}1" ]; then echo "${b}1"; else echo "$b"; fi
		return
	done
}
board_info() { $GX_CART info 2>/dev/null; }   # "board B mode console fw 1.4.2-p2.4 cart ..."
field() { echo "$2" | awk -v k="$1" '{ for (i = 1; i < NF; i++) if ($i == k) { print $(i + 1); exit } }'; }

# copy $1 (named $3) onto the loader at USB device $2, then wait for the reader (sets info)
flash_loader() {
	f=$1; port=$2; nm=${3:-$(basename "$1")}
	say "step 30 Waiting for the board's update drive"
	t=0; p=""
	while [ $t -lt 30 ]; do
		if is_loader "$port"; then
			p=$(loader_disk "$port"); [ -n "$p" ] && { [ -b "$DEV/$p" ] || [ -n "$GXRU_TEST" ]; } && break
		fi
		p=""; nap; t=$((t + 1))
	done
	if [ -z "$p" ]; then
		[ "${BOOTSEL_RC:-0}" != 0 ] && [ -n "$(usb_find 2e25 988c)" ] && fail "the board didn't accept the update command"
		fail "the board's update drive didn't appear"
	fi
	say "step 45 Copying $nm to the board. Don't switch off"
	mkdir -p "$MNT"; umount "$MNT" 2>/dev/null
	mount -t vfat -o rw,sync "$DEV/$p" "$MNT" 2>>"$RLOG" || fail "couldn't open the board's update drive ($p)"
	[ -f "$MNT/INFO_UF2.TXT" ] || { umount "$MNT"; fail "that drive isn't the RP2350 loader (no INFO_UF2.TXT)"; }
	say "loader: $(tr '\r\n' '  ' < "$MNT/INFO_UF2.TXT")"
	cp "$f" "$MNT/archgx.uf2" 2>>"$RLOG"; rc=$?
	sync; umount "$MNT" 2>/dev/null || umount -l "$MNT" 2>/dev/null
	# the loader restarts the board as soon as the last block is written, so
	# the copy can report an error after a good flash: the reader decides
	[ $rc = 0 ] || say "copy ended with an error ($rc); checking the board"
	say "step 80 Restarting the board"
	t=0
	while [ $t -lt 30 ]; do
		[ -n "$(usb_find 2e25 988c)" ] && break
		[ -n "$(usb_find 2e8a 000f)" ] && [ $t -ge 15 ] && fail "the board is still waiting for firmware"
		nap; t=$((t + 1))
	done
	[ -n "$(usb_find 2e25 988c)" ] || fail "the board didn't come back as the cart reader"
	t=0; info=""
	while [ $t -lt 10 ]; do info=$(board_info) && [ -n "$info" ] && break; nap; t=$((t + 1)); done
	[ -n "$info" ] || fail "the board is back but doesn't answer (firmware older than 1.1?)"
}

usage() { sed -n '11,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

# ------------------------------------------------------------------------------
yes=""; [ "$1" = -y ] && { yes=1; shift; }
case "$1" in
check)  [ -n "$2" ] || usage; uf2_check "$2"; exit ;;
-h|--help) usage ;;
esac
mkdir -p "$LOGD" 2>/dev/null

if [ "$1" = recover ]; then
	port=$(usb_find 2e8a 000f)
	[ -n "$port" ] || { echo "nothing to recover: no board waiting in its loader"; exit 0; }
	arg=$2
	set -- $(cat "$BOARD_FILE" 2>/dev/null)
	want=$1; known=$2
	case "$arg" in
	A|a|B|b) want=$(echo $arg | tr ab AB); known="" ;;          # told which board: trust it
	?*)	set -- $(uf2_check "$arg"); [ "$1" = ok ] || { shift; fail "$(basename "$arg"): $*"; }
		want=$2; known=""; pick="$3 $arg" ;;
	esac
	[ -n "$want" ] || fail "which board is it? Run: gx-reader-update recover A (or B)"
	[ -z "$known" ] || [ "$known" = "$port" ] || fail "the RP2350 drive at USB $port isn't where the reader was ($known): left alone (gx-reader-update recover A or B to flash it anyway)"
	set -- ${pick:-$(fw_list | head -1)}
	[ -n "$2" ] || fail "no Rev $want firmware in $FW_DIR"
	say "recover: Rev $want board at USB $port, flashing $1 from $(basename "$2")"
	flash_loader "$2" "$port"
	echo "$want $port $(field fw "$info")" > "$BOARD_FILE" 2>/dev/null
	say "done $(field fw "$info")"; sync; exit 0
fi

[ "$1" = list ] && list=1 || list=""
# the board now
info=$(board_info)
if [ -z "$info" ]; then
	port=$(usb_find 2e8a 000f)
	[ -n "$port" ] && fail "the board is waiting in its loader: run gx-reader-update recover"
	fail "no GX Reader board found (stock reader, or not connected)"
fi
want=$(field board "$info"); have=$(field fw "$info"); port=$(usb_find 2e25 988c)
echo "$want $port $have" > "$BOARD_FILE" 2>/dev/null
[ -n "$list" ] && { fw_list; exit 0; }

if [ -n "$1" ]; then f=$1
else
	set -- $(fw_list | head -1); f=$2
	[ -n "$f" ] || fail "no Rev $want firmware in $FW_DIR (copy gxreader_$(echo $want | tr AB ab).uf2 there)"
fi
set -- $(uf2_check "$f")
[ "$1" = ok ] || { shift; fail "$(basename "$f"): $*"; }
[ "$2" = "$want" ] || fail "$(basename "$f") is for Rev $2; this board is Rev $want"
v=$3
pidof retroarch > /dev/null && fail "a game is running: quit it first"
pidof gx-cart > /dev/null && fail "the reader is busy (copying from a cart): wait for it to finish"

if [ -z "$yes" ]; then
	printf 'Rev %s board, firmware %s. Install %s from %s? [y/N] ' "$want" "$have" "$v" "$(basename "$f")"
	read a; case "$a" in y|Y|yes) ;; *) echo "nothing changed"; exit 1 ;; esac
fi
say "updating Rev $want board at USB $port: $have -> $v ($(basename "$f"), $(stat -c %s "$f") bytes)"
cp "$f" /tmp/.gxru.uf2 || fail "couldn't read $(basename "$f")"     # the SD card stays free while the board restarts
say "step 10 Restarting the board in update mode"
# The board restarts 50 ms after taking the command, so the USB transfer can
# report an error even when it worked (seen on hardware, beta12). Log it and
# let the update drive decide: only if no drive appears was it refused.
out=$($GX_CART bootsel 2>&1); BOOTSEL_RC=$?
say "bootsel: exit $BOOTSEL_RC${out:+ ($out)}"
trap 'rm -f /tmp/.gxru.uf2' EXIT
flash_loader /tmp/.gxru.uf2 "$port" "$(basename "$f")"
now=$(field fw "$info")
echo "$(field board "$info") $port $now" > "$BOARD_FILE" 2>/dev/null
[ "$now" = "$v" ] || fail "the board restarted with $now, not $v"
say "done $now"; sync
