#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# gx-start.sh - ArchGX startup and game launcher for the RetroN GX
# Part of ArchGX (https://github.com/ArchGX/ArchGX)
#
# Started by rcS once Weston is up. Replaces Hyperkin's check_firmware,
# tgdumper-loading, menu and shell scripts. Uses ArchGX's own tools
# (pce-launcher, pce-normalize, fix_storage.sh, ArchGX's RetroArch build)
# plus the console's existing Beetle PCE Fast core (HuCards, CD games) and
# ArchGX's build of Beetle SuperGrafx (SuperGrafx games).
#
#   cart in the slot  -> dump is cleaned, identified (gamedb), filed in games/, played
#   no cart           -> game picker; the chosen game is played
#   game ends         -> back to the picker
#   cart pulled       -> a running cart game saves and quits
#
# Logs (FAT partition): logs/gx-start.log, logs/retroarch.log (last game)
#
# Card layout (FAT partition, /userdata/rom):
#   games/              ROMs. A file name never changes once created. HuCards (.pce),
#                       SuperGrafx (.sgx) and CD games (.cue/.chd/.ccd/.m3u, loose
#                       or one folder per game)
#   bios/               CD System Card (syscard3.pce etc.); a System Card in the
#                       slot is saved here
#   saves/              battery saves (.srm) and save states, named after the ROM file
#   titles.txt          "file<TAB>title": names shown in the picker (Rename edits this)
#   archgx-settings.cfg Options menu choices
#   recent.txt          recently played games
#   screenshots/        in-game screenshots
#   gamedb-local.csv    your own game entries (same columns as the built-in gamedb.csv:
#                       crc32,header,title,region,notes - opens in any spreadsheet);
#                       naming an unknown HuCard in the picker adds it here

GAMES=/userdata/rom/games
LOGD=/userdata/rom/logs
LOG=$LOGD/gx-start.log
TMP=/tmp/gx
RA_FIFO=/tmp/gx/ra.cmd               # RetroArch stdin commands (in-game menu)
STATES_TMP=/tmp/gx/states            # RetroArch's working save state (slot 0) lives in RAM
GX_SET_CFG=/tmp/gx/settings-ra.cfg   # RetroArch settings generated from archgx-settings.cfg
FILTER_DIR=/usr/lib/retroarch/filters/video
CART_MNT=/media/usb1                 # pce-launcher watches this path
CART_FILE=$CART_MNT/Test_pcengine.pce
CORE=/usr/lib/libretro/beetlepcefast_libretro.so
SGX_CORE=/usr/lib/libretro/mednafen_supergrafx_libretro.so   # ArchGX build (GP2)
SYS_DIR=/userdata                    # RetroArch system directory: the cores look for BIOS files here
RA_CFG=/userdata/retroarch/retroarch.cfg
CORE_OPTS=/userdata/retroarch/retroarch-core-options.cfg
GX_RA_CFG=/etc/gx-retroarch.cfg      # our settings on top of the stock config (saves folder, simple menu)
GX_ADV_CFG=/etc/gx-retroarch-advanced.cfg   # "RetroArch (advanced)": the full menu
GX_RESUME_CFG=/etc/gx-resume.cfg     # Resume: load <game>.state.auto at start
RA_DIR=/userdata/retroarch           # rcS copies RA_STORE here (RAM) at every boot
RA_STORE=/userdata/retroarch_org     # persistent copy on the userdata partition
ROM=/userdata/rom
SAVES=$ROM/saves
BIOS_DIR=$ROM/bios
TITLES=$ROM/titles.txt
LOCAL_DB=$ROM/gamedb-local.csv
SETTINGS=$ROM/archgx-settings.cfg      # Options menu choices (aspect, filter, volume...)
RECENT=$ROM/recent.txt               # recently played games, newest first (library order)
BASE_DB=/usr/share/archgx/gamedb.csv
VID=2e25 PID=988c                    # BTE "TG Dumper" (cart slot + pad ports)
SYS=${SYS:-/sys}                     # overridable for simulation only
export SDL_AUDIODRIVER=pulseaudio SDL_ASSERT=always_ignore XDG_RUNTIME_DIR=/var/run HOME=/userdata

log() { echo "$(cut -d' ' -f1 /proc/uptime)s $*" >> "$LOG"; sync; }   # sync: survive power-off

# block device (e.g. sda1) of the reader's mass-storage interface, if present
reader_part() {
	for d in "$SYS"/bus/usb/devices/*; do
		[ "$(cat "$d/idVendor" 2>/dev/null)" = $VID ] &&
		[ "$(cat "$d/idProduct" 2>/dev/null)" = $PID ] || continue
		for i in "$d"/"$(basename "$d")":*; do
			[ "$(cat "$i/bInterfaceClass" 2>/dev/null)" = 08 ] || continue
			for b in "$i"/host*/target*/*/block/*; do
				[ -d "$b" ] || continue
				b=$(basename "$b")
				[ -d "$SYS/block/$b/${b}1" ] && echo "${b}1"   # partition not up yet: try again next second
				return
			done
		done
	done
}

# Background: keep the reader mounted read-only while its disk exists.
# If the disk goes away during a cart game, the game saves and quits.
cart_watch() {
	mounted=""; seen=""; empty=0
	while :; do
		p=$(reader_part)
		if [ -n "$p" ] && [ -z "$mounted" ] && [ -b "/dev/$p" ]; then
			mkdir -p $CART_MNT
			if mount -t vfat -o ro,noexec,nodev,nosuid "/dev/$p" $CART_MNT 2>>"$LOG"; then
				mounted=$p; empty=0
				[ -z "$seen" ] && { seen=1; log "reader /dev/$p mounted read-only"; }
			fi
		elif [ -z "$p" ] && [ -n "$mounted" ]; then
			umount -l $CART_MNT 2>/dev/null; mounted=""; seen=""; log "reader removed"
			rm -f $TMP/flash_title                  # cart swap or reader reset: the game may have changed
			[ -f $TMP/cart_game ] && { log "cart pulled: stopping game"; stop_game; }
		elif [ -n "$mounted" ] && [ ! -f "$CART_FILE" ]; then
			empty=$((empty+1))   # mounted, no dump yet: remount every 3 s to see new files
			if [ $empty -ge 3 ]; then
				if ! umount $CART_MNT 2>/dev/null; then
					# busy: detach it anyway so the next mount doesn't fail with "busy" (beta14 logs)
					if [ -z "$busy_logged" ]; then
						busy_logged=1; who=""
						for pid in $(busybox fuser -m $CART_MNT 2>/dev/null); do
							who="$who $pid:$(cat /proc/$pid/comm 2>/dev/null)"
						done
						log "reader busy at unmount (${who# }), detaching"
					fi
					umount -l $CART_MNT 2>/dev/null
				fi
				mounted=""
			fi
		fi
		sleep 1
	done
}

# save and quit RetroArch (SIGTERM: upstream RetroArch's clean-quit signal)
stop_game() {
	killall -TERM retroarch 2>/dev/null || return
	n=0
	while pidof retroarch > /dev/null && [ $n -lt 30 ]; do sleep 0.1; n=$((n+1)); done
	pidof retroarch > /dev/null && { log "retroarch did not quit, killing"; killall -9 retroarch; }
}

# wait (up to $1 s) for a complete dump file on the reader
cart_ready() {
	t=0; last=-1
	while [ $t -le "$1" ]; do
		s=$(stat -c %s "$CART_FILE" 2>/dev/null || echo 0)
		[ "$s" -gt 0 ] && [ "$s" = "$last" ] && return 0
		last=$s; sleep 1; t=$((t+1))
	done
	return 1
}

# Default: RUN+SELECT opens RetroArch's menu, so the PC Engine soft reset
# (also RUN+SELECT) is turned off. RetroArch rewrites this file on exit,
# so it is set before every launch.
core_opt() {
	if grep -q "^$1 = " "$CORE_OPTS" 2>/dev/null; then
		sed -i "s/^$1 = .*/$1 = \"$2\"/" "$CORE_OPTS"
	else
		echo "$1 = \"$2\"" >> "$CORE_OPTS"
	fi
}
set_core_defaults() {
	core_opt pce_disable_softreset enabled
	core_opt sgx_disable_softreset enabled
	core_opt sgx_forcesgx enabled           # only SuperGrafx games are sent to this core
}

# What a library file is: hucard, sgx or cd. SuperGrafx HuCards are known by
# their .sgx name or their CRC32 (the core's own list plus our gamedb).
SGX_CRCS="8c4588e2 d206e241 4c2126b0 3b13af61 b486a8ed 1f041166 bebfe042 86c295a0"
game_kind() {
	case "$1" in
	*.[cC][uU][eE]|*.[cC][hH][dD]|*.[cC][cC][dD]|*.[mM]3[uU]|*.[tT][oO][cC]) echo cd ;;
	*.[sS][gG][xX]) echo sgx ;;
	*)	c=$(crc32_of "$1")
		case " $SGX_CRCS " in *" $c "*) echo sgx ;; *) echo hucard ;; esac ;;
	esac
}

# CD games need a System Card image. Use the best one found in bios/ (or
# already in the system folder), copy it where the cores look, and choose it.
# Prints the option value ("System Card 3") or nothing if there is none.
cd_bios() {
	mkdir -p "$BIOS_DIR"
	for e in "syscard3.pce:System Card 3" "syscard3u.pce:System Card 3 US" \
	         "syscard2.pce:System Card 2" "syscard2u.pce:System Card 2 US" "syscard1.pce:System Card 1"; do
		f=${e%%:*}
		if [ -f "$BIOS_DIR/$f" ]; then
			cmp -s "$BIOS_DIR/$f" "$SYS_DIR/$f" || cp "$BIOS_DIR/$f" "$SYS_DIR/$f" || continue
		fi
		[ -f "$SYS_DIR/$f" ] && { echo "${e#*:}"; return 0; }
	done
	[ -f "$BIOS_DIR/gexpress.pce" ] && cp "$BIOS_DIR/gexpress.pce" "$SYS_DIR/" 2>/dev/null
	return 1
}

# System Card HuCards (normalized CRC32) -> BIOS file name
syscard_file() {
	case "$1" in
	6d9a73ef) echo syscard3.pce ;;
	2b5b75fe) echo syscard3u.pce ;;
	52520bc6|283b74e0) echo syscard2.pce ;;
	ff2a5ec3) echo syscard2u.pce ;;
	3f9f95a4) echo syscard1.pce ;;
	51a12d90) echo gexpress.pce ;;
	esac
}

# CRC32 of a file (gzip stores it in its trailer) and the raw header bytes at 0x200
crc32_of() { gzip -c "$1" | tail -c 8 | head -c 4 | hexdump -e '1/4 "%08x"'; }
header_of() { xxd -p -s 512 -l 8 "$1" | tr -d ' \n'; }

# Title for a CRC32 (exact match) or, failing that, the raw header signature
# (used only when it points to a single title: some headers are shared).
# The local database wins over the built-in one, and within it the newest
# line wins, so naming a game again on the console corrects it.
# Both files are CSV as saved by a spreadsheet: quoted fields, CRLF, a UTF-8
# BOM and ";" separators (some Excel locales) are all accepted; codes may be
# written with or without "0x".
db_title() {
	h=$2
	case "$h" in *[!0]*) ;; *) h="" ;; esac              # blank headers (all 00 / all ff) prove nothing
	case "$h" in *[!f]*) ;; *) h="" ;; esac
	set -- "$1" "$h" "$LOCAL_DB" "$BASE_DB"
	[ -f "$LOCAL_DB" ] || set -- "$1" "$2" "$BASE_DB"      # awk stops at a missing file
	awk -v c="$1" -v h="$2" -v L="$LOCAL_DB" '
		function csv(s, f, sep,   n, i, ch, q, v) {
			n = 0; v = ""; q = 0
			for (i = 1; i <= length(s); i++) {
				ch = substr(s, i, 1)
				if (q) { if (ch == "\"") { if (substr(s, i + 1, 1) == "\"") { v = v ch; i++ } else q = 0 } else v = v ch }
				else if (ch == "\"") q = 1
				else if (ch == sep) { f[++n] = v; v = "" }
				else v = v ch
			}
			f[++n] = v; return n
		}
		function code(v, len) {
			v = tolower(v); gsub(/[ \t]/, "", v); sub(/^0x/, "", v)
			if (v !~ /^[0-9a-f]+$/) return ""
			while (length(v) < len) v = "0" v                  # a spreadsheet may drop leading zeros
			return v
		}
		{ sub(/\r$/, "") }
		FNR == 1 {
			if (substr($0, 1, 3) == "\357\273\277") $0 = substr($0, 4)
			sep = (index($0, ";") && !index($0, ",")) ? ";" : ","
			if (tolower($0) ~ /^"?crc32/) next
		}
		{
			if (csv($0, f, sep) < 3) next
			cc = code(f[1], 8); hh = code(f[2], 16); t = f[3]
			if (cc == "" || t == "") next
			if (FILENAME == L) { if (cc == c) lc = t; if (h != "" && hh == h) lh = t; next }
			if (cc == c && bc == "") bc = t
			if (h != "" && hh == h && !(t in seen)) { seen[t] = 1; nh++; bh = t }
		}
		END { if (lc != "") print lc; else if (bc != "") print bc; else if (lh != "") print lh; else if (nh == 1) print bh }
	' "$3" ${4:+"$4"} 2>/dev/null
}

# title shown for a library file: titles.txt (last entry wins), else the file name
title_of() {
	f=$(basename "$1")
	t=$(awk -F '\t' -v f="$f" '$1 == f { t = $2 } END { print t }' "$TITLES" 2>/dev/null)
	[ -n "$t" ] && echo "$t" || echo "${f%.*}"
}

set_title() { printf '%s\t%s\n' "$(basename "$1")" "$2" >> "$TITLES"; }

# FAT-safe file name from a title
# the library's own folders (also the picker's tabs)
F_PCE="$GAMES/PC Engine"; F_TG="$GAMES/TurboGrafx-16"; F_SGX="$GAMES/SuperGrafx"; F_CD="$GAMES/CD Games"
# where a new dump goes: SuperGrafx, TurboGrafx-16 (bit-swapped cart) or PC Engine
game_folder() {
	if [ "$1" = sgx ]; then echo "$F_SGX"; elif [ -n "$tg16" ]; then echo "$F_TG"; else echo "$F_PCE"; fi
}
# the tab folder a game file belongs in ("" = not a game)
tab_of() {
	case "$1" in
	*.[cC][hH][dD]) echo "$F_CD" ;;                 # one-file CD images (a loose .cue needs its tracks)
	*.[sS][gG][xX]) echo "$F_SGX" ;;
	*.[pP][cC][eE])
		if [ "$(game_kind "$1")" = sgx ]; then echo "$F_SGX"        # a known SuperGrafx game
		else case "$(basename "$1")" in
			*"(USA)"*|*"(U)"*|*"(US)"*) echo "$F_TG" ;;
			*) echo "$F_PCE" ;;
		esac; fi ;;
	esac
}
is_disc_dir() { for c in "$1"/*.cue "$1"/*.chd "$1"/*.ccd "$1"/*.m3u; do [ -f "$c" ] && return 0; done; return 1; }
sort_one() {       # $1 = a game file or a CD's folder: into its tab, unless already there
	if [ -d "$1" ]; then dst=$F_CD; else dst=$(tab_of "$1"); fi
	[ -n "$dst" ] && [ ! -e "$dst/$(basename "$1")" ] && mv "$1" "$dst/" && sn=$((sn+1))
}
# Games dropped in games/ outside the tabs (copied from a computer or a USB
# stick, loose or in folders of any name) are moved into their tabs: known
# SuperGrafx games to SuperGrafx, US games to TurboGrafx-16, CDs to CD Games.
# A folder left empty is removed; anything else stays where it is.
sort_root() {
	sn=0
	for f in "$GAMES"/*; do
		[ -e "$f" ] || continue
		case "$(basename "$f")" in "PC Engine"|"TurboGrafx-16"|SuperGrafx|"CD Games") continue ;; esac
		if [ -f "$f" ]; then sort_one "$f"
		elif is_disc_dir "$f"; then sort_one "$f"
		elif [ -d "$f" ]; then
			for g in "$f"/*; do
				if [ -f "$g" ]; then sort_one "$g"
				elif [ -d "$g" ] && is_disc_dir "$g"; then sort_one "$g"; fi
			done
			rmdir "$f" 2>/dev/null && log "library: removed the empty folder $(basename "$f")"
		fi
	done
	unwrap_cds
	[ $sn -gt 0 ] && { sync; log "library: moved $sn game(s) into their tabs"; }
}
# A CD unpacked from a zip often sits in a folder of the same name
# ("Strider/Strider/Strider.cue"): the inner folder moves up one level, so
# the game shows directly in CD Games. Folders with another name are yours
# and stay as they are.
unwrap_cds() {
	for w in "$F_CD"/*/ "$F_CD"/*/*/; do
		w=${w%/}; [ -d "$w" ] || continue
		is_disc_dir "$w" && continue
		set -- "$w"/*
		[ $# = 1 ] && [ -d "$1" ] && is_disc_dir "$1" || continue
		[ "$(basename "$1" | tr 'A-Z' 'a-z')" = "$(basename "$w" | tr 'A-Z' 'a-z')" ] || continue
		mv "$1" "$w.unwrap" && rmdir "$w" && mv "$w.unwrap" "$w" && sync && log "library: unwrapped CD folder $(basename "$w")"
	done
}

safe_name() { echo "$1" | sed 's#[\\/:*?"<>|]#-#g; s/[. ]*$//'; }

# Games still named by code (cart-<crc32>.pce, a CD's cd-<id> folder) get the
# name shown in the library, once, so the SD card reads like the library.
# Saves, recent list and read check follow; "Unknown ..." titles are left alone.
tidy_names() {
	[ -f "$TITLES" ] || return 0
	tn=0
	awk -F '\t' '{ t[$1] = $2 } END { for (f in t) print f "\t" t[f] }' "$TITLES" | while IFS='	' read -r f t; do
		case "$t" in ""|Unknown*) continue ;; esac
		case "$f" in cart-????????.pce|cart-????????.sgx|cd-*.cue) ;; *) continue ;; esac
		path=$(find "$GAMES" -name "$f" 2>/dev/null | head -1)
		[ -n "$path" ] || continue
		dir=${path%/*}; nn=$(safe_name "$t"); [ -n "$nn" ] || continue
		case "$f" in
		cd-*.cue)
			id=${f%.cue}
			[ "$(basename "$dir")" = "$id" ] || continue        # the folder already has a name
			[ -e "${dir%/*}/$nn" ] && continue
			mv "$dir" "${dir%/*}/$nn" && log "tidy: folder $id -> $nn" ;;
		*)
			ext=${f##*.}; ob=${f%.*}
			[ -e "$dir/$nn.$ext" ] && continue
			mv "$path" "$dir/$nn.$ext" || continue
			for sv in "$SAVES/$ob".*; do [ -f "$sv" ] && mv "$sv" "$SAVES/$nn${sv#$SAVES/$ob}"; done
			set_title "$dir/$nn.$ext" "$t"
			if [ -f "$RECENT" ]; then
				awk -v o="$f" -v n="$nn.$ext" '{ print ($0 == o ? n : $0) }' "$RECENT" > "$RECENT.new" && mv "$RECENT.new" "$RECENT"
			fi
			awk -F '\t' -v o="$f" -v n="$nn.$ext" '$1 == o { $1 = n; l = $0 } END { if (l != "") print l }' OFS='\t' "$READCHECK" >> "$READCHECK" 2>/dev/null
			log "tidy: $f -> $nn.$ext" ;;
		esac
	done
	sync
}

# ------------------------------------------------------- progress screen
# pce-launcher --status shows $TMP/status: message, subtitle, progress
# ("0".."100" measured, "-" activity only) and state ("error" / "done").
status() { printf '%s\n%s\n%s\n%s\n' "$1" "$2" "$3" "$4" > $TMP/status.new && mv $TMP/status.new $TMP/status; }
status_show() {
	status "$@"
	if [ -z "$STATUS_PID" ] || ! kill -0 "$STATUS_PID" 2>/dev/null; then
		/usr/bin/pce-launcher --status $TMP/status >> $LOGD/launcher.log 2>&1 &
		STATUS_PID=$!
	fi
}
status_close() {
	[ -n "$STATUS_PID" ] || return
	status "" "" "" done
	n=0; while kill -0 "$STATUS_PID" 2>/dev/null && [ $n -lt 20 ]; do sleep 0.1; n=$((n+1)); done
	kill "$STATUS_PID" 2>/dev/null; STATUS_PID=""; rm -f $TMP/status
}
show_error() { log "error: $1"; status_show "$1" "$2" "" error; sleep 3; status_close; }

# Keep RetroArch settings changed in its menu: copy them back to the
# persistent store after every session (a stock copy is kept once).
# Recovery from a PC: create an empty file "reset-retroarch-settings" on the card.
persist_ra() {
	# players are given out per game by our RetroArch patch (Controllers page);
	# keep the stored config at the stock order so it never piles up
	[ -f "$RA_DIR/retroarch.cfg" ] && sed -i -e 's/^input_player1_joypad_index = .*/input_player1_joypad_index = "0"/' -e 's/^input_player2_joypad_index = .*/input_player2_joypad_index = "1"/' -e 's/^input_player3_joypad_index = .*/input_player3_joypad_index = "2"/' -e 's/^input_player4_joypad_index = .*/input_player4_joypad_index = "3"/' -e 's/^input_player5_joypad_index = .*/input_player5_joypad_index = "4"/' "$RA_DIR/retroarch.cfg"
	for f in retroarch.cfg retroarch-core-options.cfg; do
		[ -f "$RA_DIR/$f" ] || continue
		[ -f "$RA_STORE/$f.stock" ] || cp "$RA_STORE/$f" "$RA_STORE/$f.stock" 2>/dev/null
		if ! cmp -s "$RA_DIR/$f" "$RA_STORE/$f"; then
			cp "$RA_DIR/$f" "$RA_STORE/$f.new" && mv "$RA_STORE/$f.new" "$RA_STORE/$f"
		fi
	done
	[ -d "$RA_DIR/config" ] && cp -r "$RA_DIR/config" "$RA_STORE/" 2>/dev/null   # overrides and remaps
	sync
}

# Options-menu settings -> RetroArch config for this launch (+ /tmp/gx/ra-set for
# the turbo buttons). The front switch wins if it moved since the last change.
# Debug screen (hidden: hold SELECT on About): debug.cfg, written by the picker
DEBUG_CFG=$ROM/debug.cfg
debug_opt() { v=$(sed -n "s/^$1=//p" "$DEBUG_CFG" 2>/dev/null | tr -d '\r' | tail -1); echo "${v:-$2}"; }
setting() { v=$(sed -n "s/^$1=//p" "$SETTINGS" 2>/dev/null | tr -d '\r' | tail -1); echo "${v:-$2}"; }
apply_settings() {
	aspect=$(setting aspect ""); sw=$(setting switch -1)
	now=$(cat /sys/devices/platform/adc-vol/ratio 2>/dev/null | cut -c1)
	if [ -n "$now" ] && [ "$now" != "$sw" ]; then
		aspect=$now
		if [ -f "$SETTINGS" ]; then
			sed -i -e "s/^aspect=.*/aspect=$now/" -e "s/^switch=.*/switch=$now/" "$SETTINGS"
			grep -q '^switch=' "$SETTINGS" || echo "switch=$now" >> "$SETTINGS"
		fi
	fi
	[ -z "$aspect" ] && aspect=${now:-0}
	case $(setting filter off) in
		scanlines) filt=$FILTER_DIR/ArchGX_Scanlines.filt ;;
		composite) filt=$FILTER_DIR/Blargg_NTSC_SNES_Composite.filt ;;
		*)         filt="" ;;
	esac
	smooth=$(setting smooth 0); vol=$(setting volume 10)
	if [ "$vol" -le 0 ] 2>/dev/null; then db=-80; else db=$(( (vol - 10) * 3 )); fi
	[ "$smooth" = 1 ] && sm=true || sm=false
	[ "$(setting integer 1)" = 1 ] && int=true || int=false   # integer scale, on by default (beta17)
	cat > $GX_SET_CFG <<-EOC
		aspect_ratio_index = "$aspect"
		video_filter_dir = "$FILTER_DIR"
		video_filter = "$filt"
		video_smooth = "$sm"
		video_scale_integer = "$int"
		audio_volume = "$db"
		autosave_interval = "60"
	EOC
	# autosave: RetroArch writes battery saves (CD backup RAM) every minute from
	# its own thread; run_game flushes them to the card. Debug: FPS counter.
	if [ "$(debug_opt fps 0)" = 1 ]; then
		printf 'fps_show = "true"\nvideo_font_enable = "true"\n' >> $GX_SET_CFG
	fi
	[ "$(setting flicker 0)" = 1 ] && spr=enabled || spr=disabled
	core_opt pce_nospritelimit "$spr"; core_opt sgx_nospritelimit "$spr"
	[ "$(setting palette 0)" = 1 ] && pal=Composite || pal=RGB
	core_opt pce_fast_palette "$pal"; core_opt sgx_palette "$pal"
	printf 'turbo1=%s\nturbo2=%s\norder=%s\n' "$(setting turbo1 0)" "$(setting turbo2 0)" "$(setting order '')" > $TMP/ra-set
	log "settings: aspect=$aspect filter=${filt##*/} smooth=$smooth integer=$int volume=$vol flicker=$spr palette=$pal turbo=$(setting turbo1 0)/$(setting turbo2 0)"
}

# move a game to the top of the recently played list (file names, newest first)
mark_recent() {
	b=$(basename "$1")
	{ echo "$b"; grep -v -x -F "$b" "$RECENT" 2>/dev/null | head -19; } > "$RECENT.new" && mv "$RECENT.new" "$RECENT"
}

# The display server (Weston) can die together with RetroArch (seen after many
# video-filter changes). Restart it the way rcS does; reboot if it won't come back.
ensure_display() {
	pidof weston >/dev/null && return 0
	log "display server (weston) not running: restarting it"
	rd=${XDG_RUNTIME_DIR:-/var/run}; export XDG_RUNTIME_DIR=$rd
	rm -f $rd/wayland-0 $rd/wayland-0.lock
	weston --tty=2 --idle-time=0 --log=$LOGD/weston.log &
	n=0; while [ ! -e $rd/wayland-0 ] && [ $n -lt 150 ]; do sleep 0.1; n=$((n+1)); done
	if [ -e $rd/wayland-0 ]; then log "display server restarted"; sleep 1; return 0; fi
	log "display server did not come back: restarting the console"; sync; reboot; exit 0
}

run_game() {
	title=$(title_of "$1")
	base=$(basename "$1"); base=${base%.*}
	kind=$(game_kind "$1"); core=$CORE; bios=""
	case $kind in
	sgx) if [ -f "$SGX_CORE" ]; then core=$SGX_CORE; else log "SuperGrafx core missing, using PCE core"; fi ;;
	cd)  if bios=$(cd_bios); then core_opt pce_fast_cdbios "$bios"; core_opt sgx_cdbios "$bios"
	     else show_error "CD games need a System Card" "Put syscard3.pce in the bios folder, or insert a System Card"; return; fi ;;
	esac
	mkdir -p $STATES_TMP; rm -f $STATES_TMP/*
	apply_settings
	cfgs="$GX_RA_CFG|$GX_SET_CFG"
	if [ "$2" = resume ]; then                # newest save state becomes the one loaded at start
		st=$(ls -t "$SAVES/$base".state "$SAVES/$base".state[0-9] 2>/dev/null | head -1)
		if [ -n "$st" ] && cp "$st" "$STATES_TMP/$base.state.auto"; then
			cfgs="$cfgs|$GX_RESUME_CFG"; log "resume from $(basename "$st")"
		fi
	fi
	log "play: $1 ($title) [$kind${bios:+, $bios}]"
	mark_recent "$1"
	set_core_defaults
	echo "$title" > /tmp/SelectGame.txt      # read by the console's Beetle core (per-game input code)
	status_show "Launching $title..." "" "-"
	# command channel for the in-game menu: RetroArch reads its stdin from a FIFO,
	# kept open here (fd 3) so RetroArch never sees end-of-file
	[ -f $LOGD/retroarch.log ] && mv $LOGD/retroarch.log $LOGD/retroarch.log.1 2>/dev/null
	rm -f $RA_FIFO; mkfifo $RA_FIFO; exec 3<>$RA_FIFO
	/usr/bin/retroarch -v -c $RA_CFG --appendconfig "$cfgs" -L $core "$1" < $RA_FIFO > $LOGD/retroarch.log 2>&1 &
	ra=$!
	# no measurable load progress: keep the spinner until RetroArch shows the game
	n=0; started=""
	while [ $n -lt 200 ] && kill -0 $ra 2>/dev/null; do
		grep -a -q "SET_GEOMETRY" $LOGD/retroarch.log 2>/dev/null && { started=1; break; }
		sleep 0.1; n=$((n+1))
	done
	status_close
	gt0=$(sed 's/ .*//; s/\.//' /proc/uptime)  # play time in 1/100 s, for the pace line
	ig=""
	# in-game menu (RUN + SELECT) whenever RetroArch is still running, even if the first picture took
	# longer than 20 s (Play now from an EverDrive can): without it the only way out is a reset
	[ -z "$started" ] && kill -0 $ra 2>/dev/null && log "no picture after 20 s: starting the in-game menu anyway"
	if [ -n "$started" ] || kill -0 $ra 2>/dev/null; then
		/usr/bin/pce-launcher --ingame $RA_FIFO "$SAVES/$base" "$title" >> $LOGD/ingame.log 2>&1 &
		ig=$!
	fi
	# power can be cut at any moment: flush autosaves to the card every minute
	( while sleep 60; do sync; done ) & syncer=$!
	[ "$(debug_opt usbpause 1)" = 1 ] && touch $TMP/usb_pause    # the USB log waits while a game runs
	wait $ra; rc=$?
	kill $syncer 2>/dev/null; rm -f $TMP/usb_pause; sync
	[ -n "$ig" ] && kill $ig 2>/dev/null
	exec 3>&-; rm -f $RA_FIFO
	rm -f $STATES_TMP/*; persist_ra
	log "game ended (retroarch exit $rc)"
	session_stats "$title" $rc
	[ -n "$started" ] && case $rc in 0|139) ;; *) bug_report $LOGD last-crash.zip > /dev/null && log "crash report: logs/last-crash.zip" ;; esac
	ensure_display
	if [ -z "$started" ]; then
		bug_report $LOGD last-crash.zip > /dev/null && log "crash report: logs/last-crash.zip"
		show_error "Could not start $title" "A bug report was saved: logs/last-crash.zip"
	fi
}

# dropped frames (RetroArch prints them when it closes): one line per game in
# gx-start.log, and logs/last-session.txt for the Debug screen
session_stats() {
	fr=$(grep -a "Threaded video stats" $LOGD/retroarch.log 2>/dev/null | tail -1 |
		sed -n 's/.*pushed: *\([0-9]*\).*dropped: *\([0-9]*\).*/\1 \2/p')
	set -- "$1" "$2" $fr
	case $2 in 0) ex="clean" ;; 139) ex="crashed while closing (139)" ;; *) ex="exit code $2" ;; esac
	if [ -n "$3" ] && [ "$3" -gt 0 ]; then
		pm=$(( $4 * 1000 / $3 )); fs="$4 of $3 frames dropped ($((pm / 10)).$((pm % 10))%)"
	else fs="no frame count"; fi
	log "frames: $fs"
	# pace: frames shown against the time played. A game that waits for its data runs slow
	# without dropping frames (time in the in-game menu counts as slow too). Only for
	# sessions over 60 s: in shorter ones start-up and quitting swamp the number
	gel=$(( $(sed 's/ .*//; s/\.//' /proc/uptime) - ${gt0:-0} ))
	[ -n "$3" ] && [ "$3" -gt 0 ] && [ "$gel" -gt 6000 ] &&
		log "pace: $(( $3 * 10000 / (gel * 60) ))% of full speed ($3 frames in $((gel / 100)) s)"
	printf '%s\n%s\n%s\n' "$1" "$fs" "$ex" > $LOGD/last-session.txt
}

# "RetroArch (advanced)" in the picker: the full RetroArch menu, no game loaded
run_retroarch_menu() {
	log "RetroArch (advanced) opened"
	/usr/bin/retroarch -v -c $RA_CFG --appendconfig "$GX_RA_CFG|$GX_ADV_CFG" --menu > $LOGD/retroarch.log 2>&1
	log "RetroArch (advanced) closed (exit $?)"; persist_ra
}

# copy the reader's dump in 32 KB pieces, reporting the real percentage
# ($3 = message; progress runs over the whole copy)
copy_dump() {
	size=$(stat -c %s "$CART_FILE" 2>/dev/null) || return 1
	[ "$size" -gt 0 ] || return 1
	rm -f "$2"; n=$(( (size + 32767) / 32768 )); i=0
	while [ $i -lt $n ]; do
		dd if="$1" of="$2" bs=32768 skip=$i seek=$i count=1 conv=notrunc 2>/dev/null || return 1
		i=$((i+1)); status "${3:-Reading HuCard...}" "" $((i * 100 / n)) ""
	done
	[ "$(stat -c %s "$2")" = "$size" ]
}

# is this CRC32 an exact entry in the game database (local or built-in)?
crc_known() {
	cat "$LOCAL_DB" "$BASE_DB" 2>/dev/null | tr -d '"\r' | tr 'A-F' 'a-f' |
		grep -q -E "^(0x)?0*$(echo "$1" | sed 's/^0*//')[,;]"
}

# A cart that isn't an exact database match may still be a known game in a
# non-standard form: a smaller game in a bigger read (a 768 KB game reads as
# 1 MB; flash carts hold leftovers after the game) or a region-free patch
# (huconv.py and others). Try those forms; the first known checksum becomes
# the dump, so saved games are standard ROMs.
std_form() {
	sz=$(stat -c %s $TMP/cart.pce)
	for len in $sz 786432 524288 393216 262144; do
		[ "$len" -le "$sz" ] || continue
		head -c "$len" $TMP/cart.pce > $TMP/std
		for v in - f0 d0; do
			[ "$len" = "$sz" ] && [ $v = - ] && continue          # already checked
			if [ $v = - ]; then cp $TMP/std $TMP/std2
			else pce-normalize --unregion $TMP/std $TMP/std2 $v 2>/dev/null || continue; fi
			k=$(crc32_of $TMP/std2)
			if crc_known "$k"; then
				mv $TMP/std2 $TMP/cart.pce; rm -f $TMP/std
				r=""; [ $v = - ] || r=", region byte $v"
				log "cart: standard form found ($len bytes$r) crc32 $k"
				crc=$k; return 0
			fi
		done
	done
	rm -f $TMP/std $TMP/std2; return 1
}

# identify $TMP/cart.pce: sets crc hdr title crc256 crc512 sc
identify() {
	crc=$(crc32_of $TMP/cart.pce); hdr=$(header_of $TMP/raw.pce)
	crc_known "$crc" || std_form
	title=$(db_title "$crc" "$hdr")
	# The reader may dump more than the card holds (a System Card's RAM area
	# reads as noise), so also try the checksum of the first 256 KB / 512 KB.
	sz=$(stat -c %s $TMP/cart.pce); crc256=""; crc512=""
	[ "$sz" -gt 262144 ] && { head -c 262144 $TMP/cart.pce > $TMP/pfx; crc256=$(crc32_of $TMP/pfx); }
	[ "$sz" -gt 524288 ] && { head -c 524288 $TMP/cart.pce > $TMP/pfx; crc512=$(crc32_of $TMP/pfx); }
	rm -f $TMP/pfx
	sc=$(syscard_file "$crc"); [ -z "$sc" ] && [ -n "$crc256" ] && sc=$(syscard_file "$crc256")
}

# tg16=1 when the cart's data came bit-swapped: a US TurboGrafx-16 HuCard
normalize() {
	pce-normalize $TMP/raw.pce $TMP/cart.pce > $TMP/norm.out 2>&1 || cp $TMP/raw.pce $TMP/cart.pce
	cat $TMP/norm.out >> "$LOG"
	tg16=""; if grep -q "TG16 bit-swapped" $TMP/norm.out; then tg16=1; fi
	return 0
}

ASK_GAME=""          # a new unknown HuCard: the picker asks how to play it
# the library opens on this game's tab when the game ends (the picker keeps
# its own place otherwise, in this RAM file)
focus_game() { echo "$1" > $TMP/library-pos.txt; }

# read-check.txt: "file<TAB>state<TAB>crc32" (last line wins), one line per
# HuCard in the library. state: ok = matches the game database (green in the
# picker); mismatch = the header names a known game but the checksum differs:
# a hack, a revision or a bad read (yellow); unknown = not in the database
# (grey). Lines from beta7 have no checksum and are checked again.
READCHECK=$ROM/read-check.txt
readcheck_of() { awk -F '\t' -v f="$(basename "$1")" '$1 == f { s = $2 } END { print s }' "$READCHECK" 2>/dev/null; }
readcheck_set() { printf '%s\t%s\t%s\n' "$(basename "$1")" "$2" "$3" >> "$READCHECK"; }

# check every HuCard in the library that has no read-check line yet (games
# copied from a computer, renamed ones, beta7 lines): only new files cost
# time, and only here in the menu, never while a game runs
verify_library() {
	todo=$TMP/verify.todo
	awk -F '\t' 'NF >= 3 { print $1 }' "$READCHECK" 2>/dev/null | sort -u > $TMP/verify.done
	for f in "$GAMES"/*.pce "$GAMES"/*.sgx "$GAMES"/*/*.pce "$GAMES"/*/*.sgx; do
		[ -f "$f" ] && echo "$f"
	done | while read -r f; do grep -qxF "$(basename "$f")" $TMP/verify.done || echo "$f"; done > $todo
	n=$(wc -l < $todo); i=0
	[ "$n" -gt 0 ] || { rm -f $todo; return; }
	[ "$n" -gt 2 ] && status_show "Checking new games..." "" 0 ""
	while read -r f; do
		i=$((i+1)); [ "$n" -gt 2 ] && status "Checking new games..." "$(basename "$f")" $((i * 100 / n)) ""
		sz=$(stat -c %s "$f")
		if [ $((sz % 1024)) = 512 ]; then tail -c +513 "$f" > $TMP/vf; else cp "$f" $TMP/vf; fi   # copier header
		k=$(crc32_of $TMP/vf)
		if crc_known "$k"; then st=ok
		elif [ -n "$(db_title "$k" "$(header_of $TMP/vf)")" ]; then st=mismatch
		else st=unknown; fi
		readcheck_set "$f" $st $k
	done < $todo
	rm -f $todo $TMP/vf $TMP/verify.done; sync
	log "library: checked $n new game file(s)"
	[ "$n" -gt 2 ] && status_close
}
# ------------------------------------------------------- flash carts
# GX Reader upgrade board only (gx-cart talks to it; the stock reader has no
# write commands). The library's Flash cart tab, shown only with the board,
# plays, writes, backs up or erases the flash cart in the slot. An inserted
# flash cart plays like any HuCard; an empty one opens the tab.
GX_CART=/usr/bin/gx-cart
RFW_BOARD=/userdata/reader-board        # "<rev> <usb port> <fw>" of the last GX Reader board seen (gx-reader-update)
# Is the reader our board? Asked once per reader connection, so a stock reader
# gets one unknown request per plug-in at most.
gx_board() {
	[ -x $GX_CART ] || return 1
	key=""
	for d in "$SYS"/bus/usb/devices/*; do
		[ "$(cat "$d/idVendor" 2>/dev/null)" = $VID ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = $PID ] &&
			key="$(basename "$d"):$(cat "$d/devnum" 2>/dev/null)"
	done
	[ -n "$key" ] || return 1
	set -- $(cat $TMP/gxboard 2>/dev/null)
	if [ "$1" != "$key" ]; then
		if out=$($GX_CART info 2>&1); then echo "$key yes" > $TMP/gxboard; log "reader: GX Reader board: $out"
			set -- $out; echo "$2 ${key%%:*} $6" > $RFW_BOARD; sync       # "board B mode console fw 1.4.2-p2.4 ..."
		else echo "$key no" > $TMP/gxboard; log "reader: stock (no flash commands): $out"; fi
		set -- $(cat $TMP/gxboard)
	fi
	[ "$2" = yes ]
}
# Is the cart a flash cart we can write? Sets fl_size, fl_chip. A chip that
# answers but that the reader firmware has no size for sets fl_unknown (xx/yy).
flash_info() {
	fl_unknown=""
	gx_board || return 1
	idl=$($GX_CART id 2>>"$LOG")
	set -- $idl
	if ! { [ "$1" = flash ] && [ "$2" = 1 ] && [ "${5:-0}" -gt 0 ] 2>/dev/null; }; then
		[ "$1" = flash ] && [ "$2" = 1 ] && fl_unknown=$(echo "$3/$4" | tr a-f A-F)
		m="cart: not a recognised flash cart (gx-cart id: ${idl:-no answer})"   # raw line, once per cart
		[ "$m" = "$(cat $TMP/flash_logged 2>/dev/null)" ] || { log "$m"; echo "$m" > $TMP/flash_logged; }
		return 1
	fi
	fl_size=$5
	case "$3$4" in
	01d5) fl_chip=AM29F080 ;; 04d5) fl_chip=MBM29F080A ;; 20f1) fl_chip=M29F080 ;; 01a4) fl_chip=AM29F040 ;;
	c2a4) fl_chip=MX29F040 ;; bfb7) fl_chip=SST39SF040 ;; c2d6|c258) fl_chip=MX29F800 ;; 04d6|0458) fl_chip=MBM29F800 ;; 01d6|0158) fl_chip=Am29F800 ;; *) fl_chip="Flash $3/$4" ;;
	esac
	[ "$7" = retroblaster ] && fl_chip="$fl_chip (RetroBlaster)"
	m="cart: flash cart $fl_chip ($((fl_size / 1024)) KB, $6 wiring, ${7:-gpg} cart)"
	[ "$m" = "$(cat $TMP/flash_logged 2>/dev/null)" ] || { log "$m"; echo "$m" > $TMP/flash_logged; }   # once, not every library visit
}
cart_blank() { [ "$(head -c 8192 "$CART_FILE" 2>/dev/null | tr -d '\377' | wc -c)" -eq 0 ]; }
size_text() { [ $(($1 % 1048576)) = 0 ] && echo "$(($1 / 1048576)) MB" || echo "$(($1 / 1024)) KB"; }
# Ask with pce-launcher --menu; prints the chosen number (empty = Back)
ask() { rm -f $TMP/menu; /usr/bin/pce-launcher --menu $TMP/menu "$@" >> $LOGD/launcher.log 2>&1; head -1 $TMP/menu 2>/dev/null; }

# Run gx-cart with a progress screen. $1 = title, $2 = subtitle, rest = gx-cart args.
flash_job() {
	t=$1; sub=$2; shift 2
	log "flash: gx-cart $*"
	status_show "$t" "$sub" "-" ""
	: > $TMP/gxc.out
	$GX_CART "$@" > $TMP/gxc.out 2>> "$LOG" &
	pid=$!
	while kill -0 $pid 2>/dev/null; do
		set -- $(grep '^progress' $TMP/gxc.out | tail -1)
		case "$2" in
		erase)  [ "${3:-0}" -gt 0 ] && [ "$3" -lt 100 ] && status "Erasing..." "$sub" $(($3 / 10)) "" || status "Erasing..." "$sub" "-" "" ;;
		write)  status "Writing..." "$sub" $((10 + $3 * 80 / 100)) "" ;;
		verify) status "Checking..." "$sub" $((90 + $3 / 10)) "" ;;
		esac
		sleep 0.3
	done
	wait $pid; rc=$?
	grep -v '^progress' $TMP/gxc.out >> "$LOG"
	return $rc
}
# after a write or erase the reader reconnects and reads the cart again
flash_reread() {
	status "Reading the cart again..." "" "-" ""
	n=0; while [ -f "$CART_FILE" ] && [ $n -lt 50 ]; do sleep 0.1; n=$((n+1)); done
	sleep 1; cart_ready 30
}

flash_write() {
	rm -f $TMP/pick
	PCE_LAUNCHER_MAXSIZE=$fl_size /usr/bin/pce-launcher --pick write "$GAMES" $TMP/pick >> $LOGD/launcher.log 2>&1
	rom=$(head -1 $TMP/pick 2>/dev/null)
	[ -f "$rom" ] || return 1
	name=$(title_of "$rom")
	[ "$(ask "Write $name?" "Everything on the flash cart is replaced" "!Write it" "Cancel")" = 1 ] || return 1
	if flash_job "Writing $name" "Don't remove the cart or switch off" write "$rom"; then
		log "flash: wrote $(basename "$rom")"
		flash_reread
		status_show "$name is on the cart" "" 100 ""; sleep 2; status_close
		return 0
	fi
	log "flash: write failed"
	show_error "Writing the cart failed" "Clean its contacts and try again. The old game may be gone"
	flash_reread
	return 1
}

# what the Flash cart tab shows: "state|chip|size|cart type|title" (state:
# none, notflash, unknown, blank, game). Empty with the stock reader: no tab.
flash_tab_info() {
	gx_board || return 0
	ted_kind > /dev/null && return 0                # a Turbo EverDrive: no Flash cart tab, and never flash commands
	[ -f "$CART_FILE" ] || { echo "none||||"; return; }
	flash_info || { [ -n "$fl_unknown" ] && echo "unknown|$fl_unknown|||" || echo "notflash||||"; return; }
	case "$fl_chip" in *RetroBlaster*) ty="RetroBlaster cart" ;; *) ty="Guinea Pig Games cart" ;; esac
	if cart_blank; then echo "blank|${fl_chip% (RetroBlaster)}|$(size_text $fl_size)|$ty|"
	else echo "game|${fl_chip% (RetroBlaster)}|$(size_text $fl_size)|$ty|$(head -1 $TMP/flash_title 2>/dev/null)"; fi
}

# Flash cart tab actions: play, write, backup, erase
flash_action() {
	FLASH_TAB=1                                          # back to the tab afterwards
	if [ ! -f "$CART_FILE" ]; then show_error "No HuCard in the slot" "Insert a flash cart and try again"; return; fi
	ted_kind > /dev/null && { show_error "This is a Turbo EverDrive, not a flash cart" "Its games are in the EverDrive tab"; return; }
	if ! flash_info; then
		if [ -n "$fl_unknown" ]; then show_error "Unknown flash chip $fl_unknown" "The GX Reader firmware can't write this chip yet"
		else show_error "This HuCard isn't a flash cart" "Only flash carts can be written or erased"; fi
		return
	fi
	log "flash: $1 ($fl_chip)"
	case "$1" in
	play)   FLASH_TAB=""; play_cart ;;
	write)  status_close; flash_write && { FLASH_TAB=""; play_cart; } ;;
	backup) cart_blank && { show_error "The flash cart is empty" "Nothing to back up"; return; }
	        FLASH_NOPLAY=1; play_cart; FLASH_NOPLAY="" ;;
	erase)	[ "$(ask "Erase the flash cart?" "The game on it is deleted" "Cancel" "!Erase it")" = 2 ] || return
		if flash_job "Erasing the flash cart" "Don't remove the cart or switch off" erase; then
			rm -f $TMP/flash_title; flash_reread; status_show "Cart erased" "" 100 ""; sleep 2; status_close
		else show_error "Erasing the cart failed" "Clean its contacts and try again"; flash_reread; fi ;;
	esac
}

# ------------------------------------------------------- USB Flash HuCard (GP2.4-beta18)
# IncognitoChip's "Flash HuCard V3.0-C" (FTDI 0403:6001 + its own MCU, 1 MB
# M29F800 flash), plugged into a console USB port by its USB-C cable: written
# by gx-cart icflash, on any RetroN GX (no GX Reader board needed). The card
# can't be read back over USB, so the check reads it through the cart slot.
# The picker leaves with "__ICFLASH__:new" when the card is plugged in, and
# "__ICFLASH__" from the library's "USB Flash HuCard" entry.
# is the USB Flash HuCard (FTDI 0403:6001) on a USB port?
ic_usb() {
	for d in /sys/bus/usb/devices/*; do
		[ "$(cat $d/idVendor 2>/dev/null)" = 0403 ] && [ "$(cat $d/idProduct 2>/dev/null)" = 6001 ] && return 0
	done
	return 1
}
# the card must not be in the HuCard slot while its USB cable is in: both
# power it and the reader stops answering (seen in beta18). Waits for it to
# come out; fails if cancelled.
ic_slot_clear() {
	[ -f "$CART_FILE" ] || return 0
	log "icflash: a card is in the HuCard slot: asking to take it out"
	status_show "Take the card out of the HuCard slot" "Don't have it in the slot and on USB at the same time" "-" cancel
	t=0
	while [ -f "$CART_FILE" ] && [ $t -lt 240 ]; do
		[ -f $TMP/status.abort ] && { rm -f $TMP/status.abort; status_close; return 1; }
		sleep 0.5; t=$((t + 1))
	done
	status_close
	[ -f "$CART_FILE" ] && return 1
	return 0
}
ic_write() {
	ic_slot_clear || return 1
	rm -f $TMP/pick
	PCE_LAUNCHER_MAXSIZE=1048576 /usr/bin/pce-launcher --pick write "$GAMES" $TMP/pick >> $LOGD/launcher.log 2>&1
	rom=$(head -1 $TMP/pick 2>/dev/null)
	[ -f "$rom" ] || return 1
	name=$(title_of "$rom")
	case "$(ask "Write $name to the USB Flash HuCard?" "Everything on the card is replaced. Takes a few minutes" "!Write it" "Write it for a Japanese PC Engine" "Cancel")" in
	1) inv="" ;;
	2) inv=--invert ;;
	*) return 1 ;;
	esac
	flash_job "Writing $name" "Don't unplug the card" icflash write $inv "$rom"; rc=$?
	if [ $rc != 0 ]; then
		log "icflash: write failed ($rc)"
		if [ $rc = 2 ]; then show_error "The USB Flash HuCard isn't connected" "Plug it in again and retry"
		elif [ $rc = 4 ]; then show_error "$name is too big" "The card holds games up to 1 MB"
		else show_error "Writing the card failed" "Unplug it, plug it in again and retry"; fi
		return 1
	fi
	set -- $(grep '^rom crc' $TMP/gxc.out | head -1)
	ic_crc=$3; ic_size=$5
	grep -e '^ftdi ' -e '^time ' $TMP/gxc.out | head -2 | sed 's/^/icflash: /' | while read -r l; do log "$l"; done
	log "icflash: wrote $(basename "$rom")${inv:+ (bits inverted)} (crc32 $ic_crc, $ic_size bytes)"
	status_close
	[ "$(ask "$name is on the card" "Unplug the USB cable and put the card in the HuCard slot to check it" "Check it in the slot" "Done")" = 1 ] || return 0
	ic_check "$name"
}

# wait for the card in the slot, read it as usual and compare with the game
ic_check() {
	if ic_usb; then
		status_show "Unplug the card's USB cable" "Then put it in the HuCard slot" "-" cancel
		t=0
		while ic_usb && [ $t -lt 240 ]; do
			[ -f $TMP/status.abort ] && { rm -f $TMP/status.abort; status_close; return; }
			sleep 0.5; t=$((t + 1))
		done
		ic_usb && { status_close; show_error "The card is still on USB" "Check it later by playing it from the slot"; return; }
	fi
	status_show "Put the card in the HuCard slot" "" "-" cancel
	t=0
	while [ ! -f "$CART_FILE" ] && [ $t -lt 240 ]; do
		[ -f $TMP/status.abort ] && { rm -f $TMP/status.abort; status_close; return; }
		sleep 0.5; t=$((t + 1))
	done
	[ -f "$CART_FILE" ] || { show_error "No card in the slot" "Check it later by playing it from the slot"; return; }
	status "Reading the card..." "" "-" ""
	cart_ready 30 && copy_dump "$CART_FILE" $TMP/raw.pce "Reading the card..." ||
		{ show_error "Could not read the card" "Clean its contacts and try again"; return; }
	normalize
	got=$(crc32_of $TMP/cart.pce)
	sz=$(stat -c %s $TMP/cart.pce)
	if [ "$got" != "$ic_crc" ] && [ "$sz" -gt "$ic_size" ]; then
		head -c "$ic_size" $TMP/cart.pce > $TMP/icpfx; got=$(crc32_of $TMP/icpfx); rm -f $TMP/icpfx
	fi
	if [ "$got" = "$ic_crc" ]; then
		log "icflash: slot check ok (crc32 $got${tg16:+, bit-swapped})"
		status_show "The card matches $1" "Play it from the HuCard slot" 100 ""; sleep 3; status_close
	else
		log "icflash: slot check MISMATCH (card crc32 $got, $sz bytes; game crc32 $ic_crc)"
		show_error "The card doesn't match $1" "Write it again; if it keeps failing, send the logs"
	fi
}

# ------------------------------------------------------- Turbo EverDrive
# Works with Turbo EverDrive PRO / CORE and v2, on the GX Reader board with
# firmware 1.3 or later only (gx-cart reads the EverDrive's SD card through
# the board; the stock reader can't, so none of this shows with it).
# An EverDrive in the slot opens the EverDrive tab: its SD card's folders as
# on the cart. A game played from it is copied into the library on the way
# (US HuCards to TurboGrafx-16, others to PC Engine, CDs to CD Games/<game>),
# so it plays from the SD card next time, with or without the EverDrive.
# ted_kind: prints pro or v2 (asked once per cart insert), fails otherwise.
ted_kind() {
	gx_board || return 1
	tk="$(cut -d' ' -f1 $TMP/gxboard 2>/dev/null):$(stat -c %Y "$CART_FILE" 2>/dev/null)"
	set -- $(cat $TMP/tedkind 2>/dev/null)
	if [ "$1" != "$tk" ] || [ -z "${tk##*:}" ]; then          # no dump file yet: ask every time
		k=$($GX_CART ted detect 2>>"$LOG"); k=${k#ted }
		[ "$k" = pro ] || [ "$k" = v2 ] || k=none
		[ "$k" != none ] && [ "$2" != "$k" ] && log "cart: Turbo EverDrive ($k)"
		echo "$tk $k" > $TMP/tedkind
		set -- "$tk" "$k"
	fi
	[ "$2" = pro ] || [ "$2" = v2 ] || return 1
	echo "$2"
}
# where a game file from the EverDrive goes in the library ("" = not a game)
ed_dest() {
	b=$(basename "$1")
	case "$1" in                      # put there by Copy to EverDrive: the same library folder
	ArchGX/*/*) case "$1" in *..*) ;; *) d=${1#ArchGX/}; echo "$GAMES/${d%/*}"; return ;; esac ;;
	esac
	case "$b" in
	*.[cC][uU][eE]|*.[cC][cC][dD]|*.[cC][hH][dD]) echo "$F_CD/${b%.*}" ;;
	*.[pP][cC][eE]|*.[sS][gG][xX]) tab_of "$b" ;;
	esac
}
mb_text() { x=$(($1 * 10 / 1048576)); echo "$((x / 10)).$((x % 10)) MB"; }
# Copy one game (with every file a .cue or .ccd names) off the EverDrive, with
# progress, time left and II to cancel. $1 = title, $2 = file on the cart,
# $3 = library folder. 0 ok, 1 error, 2 cancelled, 4 not enough space.
ed_job() {
	et=$1; es=$2; ed=$3
	log "everdrive: copy $es -> $ed"
	rm -f $TMP/status.abort; : > $TMP/ted.out
	status_show "$et" "Reading the EverDrive..." "-" cancel
	mkdir -p "$ed" || return 1
	$GX_CART ted getset "$es" "$ed" > $TMP/ted.out 2>> "$LOG" & epid=$!
	et0=$(cut -d. -f1 /proc/uptime)
	while kill -0 $epid 2>/dev/null; do
		sleep 0.3
		if [ -f $TMP/status.abort ]; then
			kill $epid 2>/dev/null; wait $epid
			rm -f "$ed"/*.part; rmdir "$ed" 2>/dev/null
			rm -f $TMP/status.abort; log "everdrive: copy cancelled"; return 2
		fi
		set -- $(grep '^progress' $TMP/ted.out | tail -1)
		[ "$2" = copy ] || continue
		el=$(( $(cut -d. -f1 /proc/uptime) - et0 )); sub="$(mb_text $4) of $(mb_text $5)"
		if [ "$4" -gt 0 ] && [ $el -ge 3 ] && [ "$3" -lt 100 ]; then
			left=$(( el * ($5 - $4) / $4 )); sub="$sub  ·  $((left / 60)):$(printf %02d $((left % 60))) left"
		fi
		status "$et" "$sub" "$3" cancel
	done
	wait $epid; r=$?
	grep -v '^progress' $TMP/ted.out >> "$LOG"
	rm -f "$ed"/*.part
	[ $r = 0 ] || rmdir "$ed" 2>/dev/null
	[ $r = 4 ] && { set -- $(grep '^nospace' $TMP/ted.out); ed_need=$2; ed_free=$3; }
	return $r
}
# Instant play (fw 1.4+, the kernel's FUSE): gx-cart mounts the game at
# $TMP/edfs with every file at full size; reads not copied yet come from the
# cart there and then, and the game is copied into the library meanwhile.
# $1 = title, $2 = .cue on the cart, $3 = library folder, $4 = the .cue's name.
# 0 = played (and copied, or stopped by the user); 9 = couldn't mount: the
# caller falls back to play-while-copying; else as ed_job.
ed_play_instant() {
	et=$1; es=$2; ed=$3; eb=$4; mnt=$TMP/edfs
	log "everdrive: instant play $es -> $ed"
	umount -l "$mnt" 2>/dev/null; rm -f "$mnt.stop" $TMP/status.abort; : > $TMP/ted.out
	status_show "$et" "Reading the EverDrive..." "-" cancel
	$GX_CART ted mount "$es" "$ed" "$mnt" > $TMP/ted.out 2>> "$LOG" & epid=$!
	et0=$(cut -d. -f1 /proc/uptime)
	while ! grep -qx mounted $TMP/ted.out; do
		if ! kill -0 $epid 2>/dev/null; then                   # gave up before mounting
			wait $epid; r=$?
			grep -v '^progress' $TMP/ted.out >> "$LOG"
			ed_cleanup "$ed"
			[ $r = 4 ] && { set -- $(grep '^nospace' $TMP/ted.out); ed_need=$2; ed_free=$3; return 4; }
			log "everdrive: instant play not available (gx-cart $r): play while copying instead"
			return 9
		fi
		if [ -f $TMP/status.abort ]; then touch "$mnt.stop"; kill $epid 2>/dev/null; wait $epid; ed_cleanup "$ed"; rm -f $TMP/status.abort; return 2; fi
		if [ $(( $(cut -d. -f1 /proc/uptime) - et0 )) -gt 40 ]; then
			log "everdrive: instant play: no mount after 40 s"; kill $epid 2>/dev/null; wait $epid; ed_cleanup "$ed"; return 9
		fi
		sleep 0.2
	done
	log "everdrive: instant play: mounted after $(( $(cut -d. -f1 /proc/uptime) - et0 )) s"
	# head start: gx-cart fetches the start of every track first (at most ~30 s), then says "ready"
	while ! grep -qx ready $TMP/ted.out && kill -0 $epid 2>/dev/null; do
		if [ -f $TMP/status.abort ]; then ed_edfs_stop; ed_cleanup "$ed"; rm -f $TMP/status.abort; return 2; fi
		[ $(( $(cut -d. -f1 /proc/uptime) - et0 )) -gt 90 ] && break
		set -- $(grep '^progress head' $TMP/ted.out | tail -1)
		[ -n "$5" ] && status "$et" "Getting the game ready: $(mb_text $4) of $(mb_text $5)" "$3" cancel
		sleep 0.3
	done
	kill -0 $epid 2>/dev/null || { wait $epid; grep -v '^progress' $TMP/ted.out >> "$LOG"; ed_cleanup "$ed"
		log "everdrive: instant play stopped before the game started: play while copying instead"; return 9; }
	log "everdrive: instant play: ready after $(( $(cut -d. -f1 /proc/uptime) - et0 )) s"
	status "$et" "Starting. Keep the EverDrive in until the copy finishes" 100 ""; sleep 1
	status_close; focus_game "$ed/$eb"
	ed_bgstatus "${et#Copying }" &
	bgpid=$!
	run_game "$mnt/$eb"
	kill $bgpid 2>/dev/null; wait $bgpid 2>/dev/null; rm -f $TMP/bgcopy
	if ! grep -qx copied $TMP/ted.out && kill -0 $epid 2>/dev/null; then    # quit before the copy finished
		set -- $(grep '^progress' $TMP/ted.out | tail -1)
		el=$(( $(cut -d. -f1 /proc/uptime) - et0 )); sub="${3:-0}% copied"
		[ "${4:-0}" -gt 0 ] && { left=$(( el * ($5 - $4) / $4 )); sub="$sub  ·  $((left / 60)):$(printf %02d $((left % 60))) left"; }
		if [ "$(ask "Still copying ${et#Copying }" "$sub. It keeps copying unless you stop it" "Keep copying" "!Stop and delete it")" = 2 ]; then
			ed_edfs_stop; ed_cleanup "$ed"; log "everdrive: copy stopped after the game"
			status_show "Copy stopped" "The unfinished game was removed" "" ""; sleep 2; status_close
			return 0
		fi
		rm -f $TMP/status.abort
		status_show "Finishing the copy" "$et" "-" cancel
		while ! grep -qx copied $TMP/ted.out && kill -0 $epid 2>/dev/null; do
			sleep 0.5
			if [ -f $TMP/status.abort ]; then
				ed_edfs_stop; ed_cleanup "$ed"; rm -f $TMP/status.abort; log "everdrive: copy cancelled"
				status_show "Copy cancelled" "The unfinished game was removed" "" ""; sleep 2; status_close
				return 0
			fi
			set -- $(grep '^progress' $TMP/ted.out | tail -1)
			[ "$2" = copy ] && status "Finishing the copy" "${et#Copying }: $(mb_text $4) of $(mb_text $5)" "$3" cancel
		done
	fi
	ok=""; grep -qx copied $TMP/ted.out && ok=1
	ed_edfs_stop
	grep -v '^progress' $TMP/ted.out >> "$LOG"
	if [ -z "$ok" ]; then
		log "everdrive: instant play: the copy didn't finish: unfinished game removed"
		ed_cleanup "$ed"
		show_error "The copy didn't finish" "Play the game from the EverDrive tab again to copy it"
		return 0
	fi
	sync; log "everdrive: copy finished"; status_close
	return 0
}
# stop the instant-play gx-cart (it unmounts) and wait for it
ed_edfs_stop() {
	touch "$mnt.stop"; kill $epid 2>/dev/null
	n=0; while kill -0 $epid 2>/dev/null && [ $n -lt 50 ]; do sleep 0.2; n=$((n + 1)); done
	kill -9 $epid 2>/dev/null; wait $epid 2>/dev/null
	umount -l "$mnt" 2>/dev/null; rm -f "$mnt.stop"
}
# Play a CD game (.cue) while it copies: gx-cart makes the files full size, copies
# the data tracks first and says "ready"; the game starts then and the rest
# (music) keeps copying. A music track not copied yet plays silent until it
# is. After the game, any copying left is finished with progress (II cancels:
# the unfinished game is removed). $1 = title, $2 = .cue on the cart,
# $3 = library folder, $4 = the .cue's name there. 0 ok, else as ed_job.
ed_play_early() {
	et=$1; es=$2; ed=$3; eb=$4
	log "everdrive: play while copying $es -> $ed"
	rm -f $TMP/status.abort; : > $TMP/ted.out
	status_show "$et" "Reading the EverDrive..." "-" cancel
	mkdir -p "$ed" || return 1
	$GX_CART ted getset "$es" "$ed" --early > $TMP/ted.out 2>> "$LOG" & epid=$!   # normal priority: low priority starved it during play
	et0=$(cut -d. -f1 /proc/uptime); started=""
	while kill -0 $epid 2>/dev/null; do
		sleep 0.3
		if [ -f $TMP/status.abort ]; then ed_kill_partial; return 2; fi
		grep -qx ready $TMP/ted.out && { started=1; break; }
		ra=$(sed -n 's/^readyat //p' $TMP/ted.out)
		if ! grep -q '^file ' $TMP/ted.out && grep -q '^prepare ' $TMP/ted.out; then
			status "$et" "Making room on the SD card..." "-" cancel; continue
		fi
		set -- $(grep '^progress' $TMP/ted.out | tail -1)
		[ "$2" = copy ] && [ -n "$ra" ] && [ "$ra" -gt 0 ] || continue
		d=$4; [ "$d" -gt "$ra" ] && d=$ra
		el=$(( $(cut -d. -f1 /proc/uptime) - et0 )); sub="Getting ready to play: $(mb_text $d) of $(mb_text $ra)"
		[ "$d" -gt 0 ] && [ $el -ge 3 ] && { left=$(( el * (ra - d) / d )); sub="$sub  ·  $((left / 60)):$(printf %02d $((left % 60))) left"; }
		status "$et" "$sub" $((d * 100 / ra)) cancel
	done
	if [ -z "$started" ]; then                                   # finished (or failed) before "ready"
		wait $epid; r=$?
		grep -v '^progress' $TMP/ted.out >> "$LOG"
		[ $r = 0 ] || { ed_cleanup "$ed"; [ $r = 4 ] && { set -- $(grep '^nospace' $TMP/ted.out); ed_need=$2; ed_free=$3; }; return $r; }
		status_close; focus_game "$ed/$eb"; run_game "$ed/$eb"; return 0
	fi
	log "everdrive: ready to play after $(( $(cut -d. -f1 /proc/uptime) - et0 )) s, copying the rest while it runs"
	status "$et" "Starting. Keep the EverDrive in until the copy finishes" 100 ""; sleep 2
	status_close; focus_game "$ed/$eb"
	ed_bgstatus "${et#Copying }" &                                # progress line for the in-game menu
	bgpid=$!
	run_game "$ed/$eb"
	kill $bgpid 2>/dev/null; wait $bgpid 2>/dev/null; rm -f $TMP/bgcopy
	if kill -0 $epid 2>/dev/null; then                           # the game ended first: keep copying unless stopped
		set -- $(grep '^progress' $TMP/ted.out | tail -1)
		el=$(( $(cut -d. -f1 /proc/uptime) - et0 )); sub="${3:-0}% copied"
		[ "${4:-0}" -gt 0 ] && { left=$(( el * ($5 - $4) / $4 )); sub="$sub  ·  $((left / 60)):$(printf %02d $((left % 60))) left"; }
		if [ "$(ask "Still copying ${et#Copying }" "$sub. It keeps copying unless you stop it" "Keep copying" "!Stop and delete it")" = 2 ]; then
			log "everdrive: copy stopped after the game"; ed_kill_partial
			status_show "Copy stopped" "The unfinished game was removed" "" ""; sleep 2; status_close
			return 0
		fi
		rm -f $TMP/status.abort
		status_show "Finishing the copy" "$et" "-" cancel
		while kill -0 $epid 2>/dev/null; do
			sleep 0.5
			if [ -f $TMP/status.abort ]; then ed_kill_partial; return 2; fi
			set -- $(grep '^progress' $TMP/ted.out | tail -1)
			[ "$2" = copy ] && status "Finishing the copy" "${et#Copying }: $(mb_text $4) of $(mb_text $5)" "$3" cancel
		done
	fi
	wait $epid; r=$?
	grep -v '^progress' $TMP/ted.out >> "$LOG"
	if [ $r != 0 ]; then
		log "everdrive: copy failed while playing (gx-cart $r): unfinished game removed"
		ed_cleanup "$ed"
		show_error "The copy didn't finish" "Play the game from the EverDrive tab again to copy it"
		return 0
	fi
	log "everdrive: copy finished"
	status_close; return 0
}
# while a game runs: the copy's progress in $TMP/bgcopy, shown in the in-game menu (RUN + SELECT)
ed_bgstatus() {
	bgname=$1
	while kill -0 $epid 2>/dev/null; do
		set -- $(grep '^progress' $TMP/ted.out | tail -1)
		if [ "$2" = copy ] && [ "${4:-0}" -gt 0 ]; then
			el=$(( $(cut -d. -f1 /proc/uptime) - et0 )); left=$(( el * ($5 - $4) / $4 ))
			printf 'Copying %s: %s%%  ·  %s:%02d left\n' "$bgname" "$3" $((left / 60)) $((left % 60)) > $TMP/bgcopy.new && mv $TMP/bgcopy.new $TMP/bgcopy
		fi
		sleep 2
	done
	rm -f $TMP/bgcopy
}
ed_kill_partial() {
	kill $epid 2>/dev/null; wait $epid
	ed_cleanup "$ed"; rm -f $TMP/status.abort; log "everdrive: copy cancelled"
}
# remove an unfinished game folder (only one gx-cart marked as being copied)
ed_cleanup() {
	rm -f "$1"/*.part
	[ -f "$1/.archgx-copying" ] && { rm -f "$1"/* "$1/.archgx-copying" "$1/.archgx-blocks"; }
	rmdir "$1" 2>/dev/null
}
# at start: a copy from the EverDrive cut short by a reset or power cut leaves its folder marked
# .archgx-copying; remove it so a half-copied game never shows in the library
sweep_unfinished() {
	find "$GAMES" -maxdepth 4 -name .archgx-copying 2>/dev/null | while read -r m; do
		d=${m%/.archgx-copying}
		ed_cleanup "$d"; log "everdrive: removed an unfinished copy at start: ${d#$GAMES/}"
	done
}
ed_fail() {   # $1 = ed_job's result
	case $1 in
	2) status_show "Copy cancelled" "" "" ""; sleep 2; status_close ;;
	4) show_error "Not enough space on the SD card" "$(mb_text ${ed_need:-0}) needed, $(mb_text ${ed_free:-0}) free" ;;
	*) show_error "Copying from the EverDrive failed" "Check its SD card, re-insert the cart and try again" ;;
	esac
}
# the game files in a folder of the EverDrive, one level of subfolders deep
# (a folder of CD games): "path" lines
ed_games_in() {
	$GX_CART ted ls "$1" 2>>"$LOG" | while read -r t rest; do
		case "$t" in
		f) n=${rest#* }; case "$n" in *.[pP][cC][eE]|*.[sS][gG][xX]|*.[cC][uU][eE]|*.[cC][cC][dD]|*.[cC][hH][dD]) echo "${1:+$1/}$n" ;; esac ;;
		d) [ "$2" = deep ] || continue
		   $GX_CART ted ls "${1:+$1/}$rest" 2>>"$LOG" < /dev/null | while read -r t2 r2; do
			n2=${r2#* }
			[ "$t2" = f ] && case "$n2" in *.[cC][uU][eE]|*.[cC][cC][dD]|*.[cC][hH][dD]) echo "${1:+$1/}$rest/$n2" ;; esac
		   done ;;
		esac
	done
}
# Copy a library game to the EverDrive's SD card (TED PRO only), into ArchGX/<same
# folders as the library>: a .cue with every file it names, a .ccd with its .img/.sub,
# else the one file. gx-cart writes each file, reads it back and compares the CRC; a
# file already there at the same size is skipped. II cancels: files written in this
# run are deleted from the cart. $1 = the game in the library.
ed_put() {
	pg=$1; pb=$(basename "$pg"); pt=$(title_of "$pb")
	case "$(ted_kind)" in
	pro) ;;
	v2) show_error "Copying to the EverDrive needs a TED PRO" "The TED v2 can only be filled from a PC"; return ;;
	*) show_error "No Turbo EverDrive in the slot" "Insert a TED PRO and try again"; return ;;
	esac
	rel=${pg#$GAMES/}; pd=$(dirname "$rel"); [ "$pd" = . ] && pd=""
	cdir="ArchGX${pd:+/$pd}"
	set -- "$pg"
	case "$pb" in
	*.[cC][uU][eE])
		while IFS= read -r l; do
			l=$(printf '%s' "$l" | tr -d '\r'); l=${l#"${l%%[! 	]*}"}
			case "$l" in [Ff][Ii][Ll][Ee]\ *) ;; *) continue ;; esac
			n=${l#* }; case "$n" in \"*) n=${n#\"}; n=${n%%\"*} ;; *) n=${n%% *} ;; esac
			n=$(basename "$n"); [ -f "$(dirname "$pg")/$n" ] && set -- "$@" "$(dirname "$pg")/$n"
		done < "$pg" ;;
	*.[cC][cC][dD])
		for x in img sub IMG SUB; do [ -f "${pg%.*}.$x" ] && set -- "$@" "${pg%.*}.$x"; done ;;
	esac
	log "everdrive: copy to the EverDrive $rel -> $cdir ($# files)"
	rm -f $TMP/status.abort; : > $TMP/ted.out
	status_show "Copying to the EverDrive" "$pt" "-" cancel
	$GX_CART ted put "$cdir" "$@" > $TMP/ted.out 2>> "$LOG" & epid=$!
	et0=$(cut -d. -f1 /proc/uptime)
	while kill -0 $epid 2>/dev/null; do
		sleep 0.3
		if [ -f $TMP/status.abort ]; then
			kill $epid 2>/dev/null; wait $epid
			grep '^file ' $TMP/ted.out | while read -r _ rest; do $GX_CART ted rm "$cdir/${rest% *}" 2>> "$LOG"; done
			rm -f $TMP/status.abort; log "everdrive: copy to the EverDrive cancelled"
			status_show "Copy cancelled" "Nothing was left half-copied on the EverDrive" "" ""; sleep 2; status_close
			return
		fi
		ph=$(grep -E '^(file|verify) ' $TMP/ted.out | tail -1 | cut -d' ' -f1)
		set -- $(grep '^progress' $TMP/ted.out | tail -1)
		[ -n "$5" ] && [ "$5" -gt 0 ] || continue
		if [ "$ph" = verify ]; then status "Copying to the EverDrive" "$pt: checking the copy" "$3" cancel
		else
			el=$(( $(cut -d. -f1 /proc/uptime) - et0 )); sub="$pt: $(mb_text $4) of $(mb_text $5)"
			[ "$4" -gt 0 ] && [ $el -ge 3 ] && { left=$(( el * ($5 - $4) / $4 )); sub="$sub  ·  $((left / 60)):$(printf %02d $((left % 60))) left"; }
			status "Copying to the EverDrive" "$sub" "$3" cancel
		fi
	done
	wait $epid; r=$?
	grep -v '^progress' $TMP/ted.out >> "$LOG"
	case $r in
	0)  if grep -q '^ok ' $TMP/ted.out; then status_show "$pt is on the EverDrive" "$cdir" 100 ""
	    else status_show "$pt is already on the EverDrive" "$cdir" 100 ""; fi
	    log "everdrive: copied to the EverDrive"; sleep 2; status_close ;;
	4)  show_error "Not enough space on the EverDrive" "Make room on its SD card and try again" ;;
	5)  show_error "The copy on the EverDrive didn't match" "It was removed. Check the EverDrive's SD card and try again" ;;
	*)  show_error "Copying to the EverDrive failed" "Re-insert the cart and try again" ;;
	esac
}

# EverDrive tab actions: play, copy (one game), copydir (a whole folder)
ed_action() {
	ED_TAB=1
	case "$2" in */*) ED_DIR=${2%/*} ;; *) ED_DIR="" ;; esac       # back to the same folder afterwards
	ted_kind > /dev/null || { show_error "No Turbo EverDrive in the slot" "Insert it and try again"; return; }
	case "$1" in
	play|playnow|copy)
		b=$(basename "$2"); dd=$(ed_dest "$2")
		[ -n "$dd" ] || { show_error "ArchGX can't play this file" "$b"; return; }
		case "$2" in ArchGX/*)            # from Copy to EverDrive and still in the library: use that copy
			if [ -f "$dd/$b" ] && [ ! -f "$dd/.archgx-copying" ]; then
				log "everdrive: $2 is in the library (${dd#$GAMES/}): using that copy"
				if [ "$1" = copy ]; then status_show "$(title_of "$b") is already in the library" "${dd#$GAMES/}" 100 ""; sleep 2; status_close
				else focus_game "$dd/$b"; run_game "$dd/$b"; fi
				return
			fi ;;
		esac
		case "$1:$b" in
		play:*.[cC][uU][eE])                                   # CD game: start while it copies (tested, the default)
			ed_play_early "Copying $(title_of "$b")" "$2" "$dd" "$b"; r=$?
			[ $r = 0 ] || ed_fail $r
			return ;;
		playnow:*.[cC][uU][eE])                                # "Play now (experimental)": instant play, else as above
			ed_play_instant "Copying $(title_of "$b")" "$2" "$dd" "$b"; r=$?
			[ $r = 9 ] && { ed_play_early "Copying $(title_of "$b")" "$2" "$dd" "$b"; r=$?; }
			[ $r = 0 ] || ed_fail $r
			return ;;
		esac
		ed_job "Copying $(title_of "$b")" "$2" "$dd"; r=$?
		[ $r = 0 ] || { ed_fail $r; return; }
		sync
		if [ "$1" != copy ]; then status_close; focus_game "$dd/$b"; run_game "$dd/$b"
		else status_show "$(title_of "$b") is in the library" "${dd#$GAMES/}" 100 ""; sleep 2; status_close; fi ;;
	copydir)
		ED_DIR=$(dirname "/$2"); ED_DIR=${ED_DIR#/}
		status_show "Reading the EverDrive..." "$2" "-" ""
		ed_games_in "$2" deep > $TMP/ed.list
		n=$(wc -l < $TMP/ed.list); i=0; ok=0; r=0
		[ "$n" -gt 0 ] || { show_error "No games in this folder" "$2"; return; }
		while read -r g; do
			i=$((i + 1)); b=$(basename "$g"); dd=$(ed_dest "$g")
			case "$b" in *.[pP][cC][eE]|*.[sS][gG][xX]) in_library "$b" && { ok=$((ok + 1)); continue; } ;; esac
			ed_job "Copying $i of $n: $(title_of "$b")" "$g" "$dd" < /dev/null; r=$?
			[ $r = 0 ] || break
			ok=$((ok + 1))
		done < $TMP/ed.list
		sync
		log "everdrive: folder $2: $ok of $n games in the library"
		if [ $r = 0 ]; then status_show "$n game$( [ $n = 1 ] || echo s) in the library" "$2" 100 ""; sleep 2; status_close
		else ed_fail $r; fi ;;
	esac
}

play_cart() {
	if ted_kind > /dev/null; then              # a Turbo EverDrive: its own tab, not a HuCard to dump
		log "cart: Turbo EverDrive in the slot: EverDrive tab"; status_close; ED_TAB=1; ED_DIR=""; return
	fi
	status_show "Reading HuCard..." "" "-"          # the reader's own read: no progress visible
	cart_ready 30 || { show_error "Could not read the HuCard" "Check the card and try again"; return; }
	FLASH_CART=""
	if gx_board && flash_info; then                   # a flash cart (GX Reader board only)
		FLASH_CART=1
		if cart_blank; then log "cart: empty flash cart"; status_close; FLASH_TAB=1; return; fi
	fi
	copy_dump "$CART_FILE" $TMP/raw.pce || { rm -f $TMP/raw.pce; show_error "Could not read the HuCard" "Check the card and try again"; return; }
	cp "${CART_FILE%.pce}.crc" $LOGD/last-cart.crc 2>/dev/null   # reader's own .crc file, kept for study
	status "Identifying game..." "" "-" ""
	normalize || { show_error "Could not prepare the game"; return; }
	identify
	unstable=""
	# Worn contacts can flip bits. Anything that isn't an exact database match
	# is read again; if the two reads differ, a third read settles every byte
	# by majority vote.
	sgxc=""; case " $SGX_CRCS " in *" $crc "*|*" $crc512 "*) sgxc=1 ;; esac
	if [ "$(debug_opt readtwice 0)" = 1 ] || { [ -z "$sc" ] && [ -z "$sgxc" ] && ! crc_known "$crc"; }; then
		cp $TMP/raw.pce $TMP/raw1.pce
		sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null   # read the cart again, not the cache
		if copy_dump "$CART_FILE" $TMP/raw2.pce "Checking the read..."; then
			if cmp -s $TMP/raw1.pce $TMP/raw2.pce; then
				log "cart: second read identical"
			else
				log "cart: second read differs, reading a third time"
				sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
				if copy_dump "$CART_FILE" $TMP/raw3.pce "Checking the read again..."; then
					pce-normalize --vote $TMP/raw1.pce $TMP/raw2.pce $TMP/raw3.pce $TMP/raw.pce >> "$LOG" 2>&1
					v=$?
					if [ $v = 2 ]; then          # some bytes differed all three times: not a usable read
						rm -f $TMP/raw*.pce $TMP/cart.pce
						log "cart: no clean read (bytes differed in all three reads): not added"
						show_error "Couldn't get a clean read of this HuCard" "Clean its contacts, insert it again and retry"
						return
					fi
					[ $v = 0 ] || cp $TMP/raw1.pce $TMP/raw.pce
					unstable=1; normalize; identify
				fi
			fi
		fi
		rm -f $TMP/raw1.pce $TMP/raw2.pce $TMP/raw3.pce
	fi
	if [ -n "$title" ]; then log "cart: identified as \"$title\" (crc32 $crc, header $hdr)"
	else log "cart: not in the game database (crc32 $crc, header $hdr)"; fi
	[ -n "$crc256" ] && log "cart: first 256 KB crc32 $crc256${crc512:+, first 512 KB crc32 $crc512}"
	if [ -n "$sc" ]; then                          # a System Card: keep it as the CD BIOS
		[ "$(syscard_file "$crc")" = "$sc" ] || { head -c 262144 $TMP/cart.pce > $TMP/cart.trim && mv $TMP/cart.trim $TMP/cart.pce; }
		mkdir -p "$BIOS_DIR"
		if cp $TMP/cart.pce "$BIOS_DIR/$sc.part" && mv "$BIOS_DIR/$sc.part" "$BIOS_DIR/$sc" && sync; then
			log "cart: System Card saved as bios/$sc"
			rm -f $TMP/raw.pce
			status_show "System Card saved" "CD games can now be played (bios/$sc)" "" ""; sleep 3; status_close
		else
			rm -f "$BIOS_DIR/$sc.part"; show_error "Could not save the System Card" "Is the SD card full?"
		fi
		return
	fi
	status "Preparing game..." "${title:-Unknown HuCard ($crc)}" "-" ""
	ext=pce
	case " $SGX_CRCS " in *" $crc "*|*" $crc512 "*) ext=sgx ;; esac   # SuperGrafx HuCard
	case "$title" in *"Super Grafx)"*|*"(SGX)"*) ext=sgx ;; esac      # ... or named so in the database
	s=$(stat -c %s $TMP/cart.pce); game=""
	for f in "$GAMES"/*.pce "$GAMES"/*.sgx "$GAMES"/*/*.pce "$GAMES"/*/*.sgx; do   # same game already in the library?
		[ -f "$f" ] || continue
		fs=$(stat -c %s "$f")
		if [ "$fs" = "$s" ]; then cmp -s "$f" $TMP/cart.pce && { game=$f; break; }
		elif [ "$fs" = $((s + 512)) ]; then tail -c +513 "$f" | cmp -s - $TMP/cart.pce && { game=$f; break; }   # copier header
		fi
	done
	# how good is this read?
	rstate=ok
	if ! crc_known "$crc"; then [ -n "$title" ] && rstate=mismatch || rstate=unknown; fi
	[ -n "$unstable" ] && log "cart: the reads differed; the majority vote settled every byte"
	# a copy of this game marked as a bad read is replaced by a good read
	if [ -z "$game" ] && [ -n "$title" ] && [ $rstate = ok ]; then
		for f in "$GAMES"/"$(safe_name "$title")".pce "$GAMES"/"$(safe_name "$title")".sgx \
		         "$GAMES"/*/"$(safe_name "$title")".pce "$GAMES"/*/"$(safe_name "$title")".sgx; do
			[ -f "$f" ] || continue
			case "$(readcheck_of "$f")" in unstable|mismatch)
				cp $TMP/cart.pce "$f.part" && mv "$f.part" "$f" && sync && {
					readcheck_set "$f" ok $crc; game=$f; log "cart: good read replaces the bad copy $(basename "$f")"; } ;;
			esac
		done
	fi
	new=""
	if [ -z "$game" ]; then
		if [ -n "$title" ]; then
			game="$(game_folder $ext)/$(safe_name "$title").$ext"
			[ -e "$game" ] && game="$(game_folder $ext)/$(safe_name "$title") [$crc].$ext"
		else
			game=$(game_folder $ext)/cart-$crc.$ext       # the picker offers to name it (Rename)
		fi
		cp $TMP/cart.pce "$game.part" && mv "$game.part" "$game" && sync ||
			{ rm -f "$game.part"; show_error "Could not save the game" "Is the SD card full?"; return; }
		log "cart: new dump saved as $(basename "$game") ($rstate)"; new=1
		readcheck_set "$game" $rstate $crc
	fi
	rm -f $TMP/raw.pce
	# show the database title unless the user already named this file
	if [ -n "$title" ] && ! awk -F '\t' -v f="$(basename "$game")" '$1 == f { x = 1 } END { exit !x }' "$TITLES" 2>/dev/null; then
		set_title "$game" "$title"
	fi
	[ -n "$FLASH_CART" ] && title_of "$game" > $TMP/flash_title     # shown in the Flash cart tab
	if [ $rstate = mismatch ] && [ -n "$new" ]; then
		status_show "This doesn't match the known copy of $title" "It may be a hack, a revision or a bad read. Cleaning the contacts and inserting it again checks it" "" ""
		sleep 4
	fi
	if [ -z "$title" ] && [ -n "$new" ] && [ "$ext" = pce ]; then
		# unknown: let the player choose PC Engine, SuperGrafx or System Card
		status_close; ASK_GAME=$game; return
	fi
	if [ -n "$FLASH_NOPLAY" ]; then              # Back up (Flash cart tab): saved, don't play
		FLASH_NOPLAY=""; focus_game "$game"
		if [ -n "$new" ]; then status_show "Saved to the library" "$(title_of "$game")" 100 ""
		else status_show "Already in the library" "$(title_of "$game")" 100 ""; fi
		sleep 2; status_close; return
	fi
	focus_game "$game"; touch $TMP/cart_game; run_game "$game"; rm -f $TMP/cart_game
}

# "Play the CD in the drive": copy a disc from a USB CD drive into games/
# (cd-rip: progress on the status screen), then play it. A disc copied before
# is recognised by its table of contents and played straight away.
CD_DEV=/dev/sr0
# CD names by disc id (from the table of contents): cddb-local.csv (named on
# the console with Rename, newest line wins) before the built-in cddb.csv
CD_DB=/usr/share/archgx/cddb.csv
LOCAL_CDDB=$ROM/cddb-local.csv
cd_title() {
	cat "$CD_DB" "$LOCAL_CDDB" 2>/dev/null | tr -d '\r' | awk -F, -v id="$1" '
		{ k = tolower($1); sub(/^"/, "", k); sub(/^0x/, "", k) }
		k == id { t = $0; sub(/^[^,]*,/, "", t)
			if (t ~ /^"/) { t = substr(t, 2); sub(/",.*$/, "", t); gsub(/""/, "\"", t) } else sub(/,.*$/, "", t)
			if (t != "") last = t }
		END { print last }'
}
rip_cd() {
	status_show "Reading the CD..." "" "-"
	rm -f $TMP/status.abort
	# copied before (maybe renamed or moved since)? play that copy
	id=$(/usr/bin/cd-rip --id $CD_DEV 2>/dev/null | cut -d' ' -f1)
	old=""; [ -n "$id" ] && old=$(find "$GAMES" -name "cd-$id.cue" 2>/dev/null | head -1)
	if [ -n "$old" ]; then
		log "cd: disc $id is already in the library: $old"
		status_close; focus_game "$old"; run_game "$old"; return
	fi
	mkdir -p "$F_CD"
	out=$(/usr/bin/cd-rip $CD_DEV "$F_CD" $TMP/status 2>> "$LOG"); rc=$?
	case $rc in
	0|4)	cue=$(echo "$out" | tail -1)
		id=$(basename "$cue" .cue); id=${id#cd-}
		if ! awk -F '\t' -v f="$(basename "$cue")" '$1 == f { x = 1 } END { exit !x }' "$TITLES" 2>/dev/null; then
			t=$(cd_title "$id")
			set_title "$cue" "${t:-Unknown CD ($id)}"     # unknown: Rename gives it a name
			if [ -n "$t" ]; then log "cd: disc $id is \"$t\""; else log "cd: disc $id is not in the CD database"; fi
		fi
		log "cd: $cue (cd-rip exit $rc)"
		if [ $rc = 4 ]; then
			status_show "CD copied, but some sectors could not be read" "Clean the disc and copy it again if the game misbehaves" "" error; sleep 4
		fi
		status_close; focus_game "$cue"
		run_game "$cue" ;;
	2)	show_error "No disc in the drive" "Insert a PC Engine CD and try again" ;;
	3)	sleep 3; status_close ;;                     # cd-rip showed "Not enough space"
	5)	log "cd: copy cancelled"; sleep 2; status_close ;;
	*)	show_error "Could not copy the CD" "See logs/gx-start.log" ;;
	esac
}

# USB stick (FAT32) in a front port: "__USB__:import:sdb1" or "__USB__:export:sdb1".
#  import: games/, saves/, bios/ and patches/ from the stick's ArchGX folder
#          (or its top level) are copied in; files already on the card are
#          skipped; loose games are then sorted into the library's folders.
#  export: games/ and saves/ go to ArchGX/ on the stick (changed files are
#          copied again), ready to import on another console.
USB_MNT=$TMP/usb
# run a command for at most $1 seconds (a dead USB drive must not freeze the console)
with_timeout() {
	wt=$1; shift
	"$@" & wp=$!; wn=0
	while kill -0 $wp 2>/dev/null; do
		[ $wn -ge $((wt * 10)) ] && { kill -9 $wp 2>/dev/null; log "timeout after ${wt}s: $*"; return 124; }
		sleep 0.1; wn=$((wn + 1))
	done
	wait $wp
}
usb_unmount() { sync; with_timeout 30 umount $USB_MNT 2>/dev/null || umount -l $USB_MNT 2>/dev/null; }
# a game file already in one of the library's folders (imports skip it)
in_library() {
	for sd in "$F_PCE" "$F_TG" "$F_SGX" "$F_CD"; do
		[ -e "$sd/$1" ] && return 0
		for u in "$sd"/*/; do [ -e "$u$1" ] && return 0; done
	done
	return 1
}
usb_copy_list() {        # $1 = source dir, $2 = dest dir, $3 = 1: replace files of another size
	[ -d "$1" ] || return 0
	( cd "$1" && find . -type f ! -path "*/.*" ! -path "*System Volume Information*" ) | while read -r f; do
		f=${f#./}; d="$2/$f"
		[ "$2" = "$GAMES" ] && in_library "$(basename "$f")" && continue
		if [ -e "$d" ]; then
			[ "$3" = 1 ] && [ "$(stat -c %s "$1/$f")" != "$(stat -c %s "$d")" ] || continue
		fi
		echo "$1/$f	$d"
	done
}
usb_copy_one() {         # $1 = source file, $2 = dest, $3 = 1: replace a file of another size
	if [ -e "$2" ]; then
		[ "$3" = 1 ] && [ "$(stat -c %s "$1")" != "$(stat -c %s "$2")" ] || return 0
	fi
	echo "$1	$2"
}
# Copy one file with II to cancel and a watchdog: no progress for 30 s means
# the drive hangs. 0 ok, 1 error, 2 cancelled, 3 stalled.
copy_watched() {
	rm -f "$2.part"
	cp "$1" "$2.part" 2>> "$LOG" & cpid=$!
	ci=0; last=-1; still=0
	while kill -0 $cpid 2>/dev/null; do
		if [ $ci -lt 20 ]; then sleep 0.05; else sleep 0.5; fi       # small files finish in the first second
		ci=$((ci + 1))
		[ -f $TMP/status.abort ] && { kill -9 $cpid 2>/dev/null; rm -f "$2.part"; return 2; }
		[ $ci -lt 20 ] && continue
		sz=$(stat -c %s "$2.part" 2>/dev/null || echo 0)
		if [ "$sz" = "$last" ]; then still=$((still + 1)); else still=0; last=$sz; fi
		[ $still -ge 60 ] && { kill -9 $cpid 2>/dev/null; rm -f "$2.part" 2>/dev/null; return 3; }
	done
	wait $cpid || { rm -f "$2.part"; return 1; }
	mv "$2.part" "$2" || return 1
}
# ------------------------------------------------------- bug reports
# One .zip with every log and a system summary, safe to post publicly (no
# games, saves or BIOS). $1 = the folder to write it to; the file is named
# ArchGX-report-001.zip, -002... (the console has no reliable clock), or
# $2 when given. Prints the file name.
bug_report() {
	rd=$TMP/report; rm -rf $rd; mkdir -p $rd
	for f in gx-start.log gx-start.log.1 retroarch.log retroarch.log.1 launcher.log ingame.log weston.log last-session.txt last-cart.crc usb.log usb-tree.log net.log wpa.log update.log reader-update.log; do
		[ -f "$LOGD/$f" ] && tail -c 2000000 "$LOGD/$f" > "$rd/$f"
	done
	{
		cat /etc/archgx-release 2>/dev/null
		echo "uptime: $(cut -d' ' -f1 /proc/uptime) s"
		echo; echo "== card"; df -h "$ROM" 2>/dev/null
		echo; echo "== debug.cfg"; cat "$DEBUG_CFG" 2>/dev/null
		echo; echo "== archgx-settings.cfg"; cat "$SETTINGS" 2>/dev/null
		echo; echo "== USB devices"; for d in "$SYS"/bus/usb/devices/*; do
			[ -f "$d/idVendor" ] && echo "$(basename "$d") $(cat "$d/idVendor"):$(cat "$d/idProduct") $(cat "$d/product" 2>/dev/null)"; done
		echo; echo "== USB tree now"; usb_tree "at report"
		echo; echo "== kernel"; uname -a; echo "loaded modules:"; cat /proc/modules 2>/dev/null
		echo; echo "== processes"; ps 2>/dev/null
		echo; echo "== kernel messages (last 300)"; dmesg 2>/dev/null | tail -300
	} > $rd/system.txt 2>&1
	{ echo "file	state	crc32"; cat "$READCHECK" 2>/dev/null; } > $rd/games.txt
	( cd "$GAMES" 2>/dev/null && find . -type f | sed 's#^\./##' | sort ) > $rd/library-files.txt
	name=$2
	if [ -z "$name" ]; then
		sfx=_SD; [ "$1" = "$USB_MNT" ] && sfx=_USB      # where it was saved
		i=1; while [ -e "$1/ArchGX-report-$(printf %03d $i)$sfx.zip" ]; do i=$((i + 1)); done
		name=ArchGX-report-$(printf %03d $i)$sfx.zip
	fi
	zipit "$1/$name.part" $rd && mv "$1/$name.part" "$1/$name" || { rm -f "$1/$name.part"; rm -rf $rd; return 1; }
	rm -rf $rd; sync
	echo "$name"
}
# "Save bug report" (Settings tab, or the USB menu): to the stick when one is
# in, else to logs/ on the SD card
report_job() {
	dev=$1; dest=$LOGD; where="the SD card (logs folder)"
	status_show "Saving a bug report..." "" "-"
	if [ -n "$dev" ]; then
		mkdir -p $USB_MNT; umount $USB_MNT 2>/dev/null
		if with_timeout 30 mount -t vfat -o rw,noatime,shortname=mixed /dev/$dev $USB_MNT 2>> "$LOG"; then
			dest=$USB_MNT; where="the USB stick"
		else log "report: cannot mount /dev/$dev, saving to the card"; fi
	fi
	if f=$(bug_report $dest); then
		log "report: $f saved to $where"
		status "Bug report saved" "$f on $where" "" ""; sleep 4
	else
		log "report: failed"
		status "Could not save the bug report" "Is the card or stick full?" "" error; sleep 3
	fi
	[ "$dest" = $USB_MNT ] && usb_unmount
	status_close
}

# USB stick (FAT32): "__USB__:import:sdb1" or "__USB__:export:sdb1". The picker
# (pce-launcher --pick) lists what to copy; "__ALL__" means everything.
#  import: games/ (keeping its folders), saves/, bios/ and patches/ from the
#          stick's ArchGX folder (or its top level); anything else picked goes
#          to games/ and is sorted. Files the card already has are skipped.
#  export: the picked games (and their saves) to ArchGX/ on the stick.
usb_job() {
	mode=$1; dev=$2
	status_show "Opening the USB stick..." "" "-"
	mkdir -p $USB_MNT; umount $USB_MNT 2>/dev/null
	if ! with_timeout 30 mount -t vfat -o rw,noatime,shortname=mixed /dev/$dev $USB_MNT 2>> "$LOG"; then
		log "usb: cannot mount /dev/$dev"
		show_error "Can't read this USB stick" "Use a stick formatted as FAT32"; return
	fi
	status_close
	[ $mode = import ] && usb_updates
	sel=$TMP/usb.sel; rm -f $sel
	if [ $mode = import ]; then /usr/bin/pce-launcher --pick import $USB_MNT $sel >> $LOGD/launcher.log 2>&1
	else /usr/bin/pce-launcher --pick export "$GAMES" $sel >> $LOGD/launcher.log 2>&1; fi
	if [ ! -s $sel ]; then log "usb: $mode: nothing chosen"; usb_unmount; return; fi
	list=$TMP/usb.list; : > $list
	base=$USB_MNT; [ -d "$USB_MNT/ArchGX" ] && base=$USB_MNT/ArchGX
	while read -r p; do
		if [ $mode = import ]; then
			if [ "$p" = __ALL__ ]; then
				usb_copy_list "$base/games" "$GAMES"; usb_copy_list "$base/saves" "$SAVES"
				usb_copy_list "$base/bios" "$BIOS_DIR"; usb_copy_list "$base/patches" "$ROM/patches"
				continue
			fi
			rel=${p#$USB_MNT/}; rel=${rel#ArchGX/}
			case "$rel" in
			games)     d=$GAMES ;;      games/*)   d=$GAMES/${rel#games/} ;;
			saves)     d=$SAVES ;;      saves/*)   d=$SAVES/${rel#saves/} ;;
			bios)      d=$BIOS_DIR ;;   bios/*)    d=$BIOS_DIR/${rel#bios/} ;;
			patches)   d=$ROM/patches ;; patches/*) d=$ROM/patches/${rel#patches/} ;;
			*)         d=$GAMES/$(basename "$p") ;;      # loose: sorted after the copy
			esac
			if [ -d "$p" ]; then usb_copy_list "$p" "$d"
			elif ! in_library "$(basename "$p")"; then usb_copy_one "$p" "$d"; fi
		else
			out=$USB_MNT/ArchGX
			if [ "$p" = __ALL__ ]; then
				usb_copy_list "$GAMES" "$out/games" 1; usb_copy_list "$SAVES" "$out/saves" 1; continue
			fi
			d=$out/games/${p#$GAMES/}
			if [ -d "$p" ]; then usb_copy_list "$p" "$d" 1
				bases=$(find "$p" -name "*.cue" -o -name "*.chd" -o -name "*.ccd" -o -name "*.m3u" -o -name "*.pce" -o -name "*.sgx" 2>/dev/null)
			else usb_copy_one "$p" "$d" 1; bases=$p; fi
			echo "$bases" | while read -r g; do               # the game's saves go too
				[ -n "$g" ] || continue
				b=$(basename "$g"); b=${b%.*}
				for sv in "$SAVES/$b".*; do [ -f "$sv" ] && usb_copy_one "$sv" "$out/saves/$(basename "$sv")" 1; done
			done
		fi
	done < $sel >> $list
	sort -u $list -o $list
	if [ $mode = import ]; then dest=/userdata/rom; verb="Importing"; else dest=$USB_MNT; verb="Exporting"; fi
	n=$(wc -l < $list); total=0
	while IFS='	' read -r a b; do total=$((total + $(stat -c %s "$a") / 1024 + 1)); done < $list
	free=$(df -Pk "$dest" | awk 'NR == 2 { print $4 }')
	log "usb: $mode from/to $dev: $n files, $total KB (free $free KB)"
	if [ "$n" = 0 ]; then
		status_show "Nothing new to copy" "The files are already there" "" ""; sleep 3
	elif [ "$total" -gt "${free:-0}" ]; then
		show_error "Not enough space" "$((total / 1024)) MB needed, $((free / 1024)) MB free"
	else
		rm -f $TMP/status.abort
		done_kb=0; i=0; ok=0; why=""
		status_show "$verb..." "" 0 cancel
		while IFS='	' read -r a b; do
			i=$((i + 1))
			status "$verb $i of $n files..." "$(basename "$a")" $((done_kb * 100 / total)) cancel
			mkdir -p "$(dirname "$b")"
			copy_watched "$a" "$b" < /dev/null; r=$?
			case $r in
			0) ok=$((ok + 1)) ;;
			2) why=cancelled; break ;;
			3) why=stalled; log "usb: no progress for 30 s on $a"; break ;;
			*) why=error; log "usb: could not copy $a"; break ;;      # stick pulled out or full
			esac
			done_kb=$((done_kb + $(stat -c %s "$a" 2>/dev/null || echo 0) / 1024 + 1))
		done < $list
		rm -f $TMP/status.abort; sync
		[ $mode = import ] && [ $ok -gt 0 ] && sort_root
		log "usb: $mode ${why:-done}: $ok of $n files copied"
		case $why in
		cancelled) status_show "Copy cancelled" "$ok of $n files were copied" "" ""; sleep 3 ;;
		stalled)   show_error "The USB drive stopped responding: copy cancelled" "$ok of $n files were copied" ;;
		error)     show_error "Copy stopped: USB stick removed or full?" "$ok of $n files were copied" ;;
		*)         status_show "$verb done: $ok file(s)" "$([ $mode = export ] && echo "In the ArchGX folder on the stick. You can remove it now")" "" ""; sleep 3 ;;
		esac
	fi
	usb_unmount; rm -f $list $sel
	status_close
}

# ---------------------------------------------------------------- main
mkdir -p $TMP
# First start on a freshly flashed card: the storage partition is enlarged
# and formatted. That can take minutes on a big card, so it gets its own
# screen instead of a frozen boot logo (the card isn't mounted yet: logs go
# to /tmp and /userdata until it is).
if [ -x /etc/fix_storage.sh ]; then
	if /etc/fix_storage.sh --needed; then
		printf '%s\n%s\n-\n\n' "Preparing your SD card" "First start only: please wait" > $TMP/status
		/usr/bin/pce-launcher --status $TMP/status >> /tmp/launcher-boot.log 2>&1 & fsp=$!
		STATUS=$TMP/status /etc/fix_storage.sh; fsr=$?
		if [ $fsr = 0 ]; then printf '%s\n%s\n\n\n' "SD card ready" "Starting ArchGX..." > $TMP/status; sleep 2
		else sleep 15; fi                                    # leave the error on screen
		printf '\n\n\ndone\n' > $TMP/status; sleep 1; kill $fsp 2>/dev/null; rm -f $TMP/status
	else
		/etc/fix_storage.sh
	fi
fi
# A card formatted on a computer has no name: call it RETRONGX, like the
# console's own format (a name you chose is kept). Done before anything
# opens a file on the card, with the partition briefly unmounted.
GB=/dev/block/by-name/gb_rom
label_msg=""
if [ -z "$(fat-label $GB 2>/dev/null)" ] && fat-label $GB > /dev/null 2>&1; then
	sync
	if umount /userdata/rom 2>/dev/null; then
		label_msg=$(fat-label --if-empty $GB RETRONGX 2>&1)
		mount -t vfat -o rw,noatime,nodiratime,norelatime,shortname=mixed,errors=remount-ro $GB /userdata/rom ||
			{ sleep 1; mount -t vfat -o rw,noatime,nodiratime,norelatime,shortname=mixed,errors=remount-ro $GB /userdata/rom; }
	fi
fi
mkdir -p "$GAMES" "$LOGD" "$SAVES" "$BIOS_DIR" "$F_PCE" "$F_TG" "$F_SGX" "$F_CD"
[ -f "$LOG" ] && [ "$(stat -c %s "$LOG")" -gt 262144 ] && mv "$LOG" "$LOG.old"
log "==== $(cat /etc/archgx-release 2>/dev/null || echo ArchGX) ($(date))"
# the HDMI pixel clock tells 60.00 Hz (74250 kHz at 720p) from 59.94 (74176)
grep -q debugfs /proc/mounts || mount -t debugfs none /sys/kernel/debug 2>/dev/null
dclk=$(grep -o 'dclk[^ ]*' /sys/kernel/debug/dri/0/summary 2>/dev/null | head -1)
[ -n "$dclk" ] && log "display: $(grep -o '[0-9]*x[0-9]*[pi][0-9]*' /sys/kernel/debug/dri/0/summary 2>/dev/null | head -1) $dclk"
# the first-start log (kept on /userdata in case the card couldn't be formatted)
[ -f /userdata/fix_storage.log ] && cp /userdata/fix_storage.log "$LOGD/fix_storage-steps.log" 2>/dev/null
[ -n "$label_msg" ] && log "$label_msg"

# Recovery: "reset-retroarch-settings" on the card restores the stock RetroArch settings
if [ -f "$ROM/reset-retroarch-settings" ]; then
	r=""
	for f in retroarch.cfg retroarch-core-options.cfg; do
		[ -f "$RA_STORE/$f.stock" ] && cp "$RA_STORE/$f.stock" "$RA_STORE/$f" && cp "$RA_STORE/$f.stock" "$RA_DIR/$f" && r=1
	done
	rm -f "$ROM/reset-retroarch-settings"; sync
	[ -n "$r" ] && log "RetroArch settings restored to stock" || log "reset requested: settings were never changed"
fi

# One-time imports (nothing is deleted; existing files are never overwritten):
#  1. saves kept next to the ROMs in games/ -> saves/
#  2. the data/ folder of a card used with the stock firmware or older patches
#     (HuCard dumps + their saves) -> games/ + saves/
if [ ! -f "$SAVES/.imported" ]; then
	n=0
	for f in "$GAMES"/*.srm "$GAMES"/*.state*; do
		[ -f "$f" ] && [ ! -e "$SAVES/$(basename "$f")" ] && cp "$f" "$SAVES/" && n=$((n+1))
	done
	for f in "$ROM"/data/*.pce; do
		[ -f "$f" ] || continue
		b=$(basename "$f" .pce)
		case "$b" in *-fixed) continue ;; esac                    # handled with its raw dump
		src=$f; [ -f "$ROM/data/$b-fixed.pce" ] && src=$ROM/data/$b-fixed.pce
		dst=""
		for g in "$GAMES"/*.pce; do [ -f "$g" ] && cmp -s "$g" "$src" && { dst=$g; break; }; done
		if [ -z "$dst" ]; then
			dst=$GAMES/$b.pce; [ -e "$dst" ] && dst="$GAMES/$b (imported).pce"
			cp "$src" "$dst" && n=$((n+1))
		fi
		for sv in "$ROM"/data/"$b".srm "$ROM"/data/"$b".state*; do
			[ -f "$sv" ] || continue
			t=$SAVES/$(basename "$dst" .pce)${sv#$ROM/data/$b}
			[ -e "$t" ] || { cp "$sv" "$t" && n=$((n+1)); }
		done
	done
	sync; touch "$SAVES/.imported"; log "one-time import: $n files copied into games/ and saves/"
fi

cart_watch &

# USB event log (read-only, for hardware work): every device that appears or
# disappears, with its ID and name, goes to logs/usb.log
usb_list() {
	for d in $SYS/bus/usb/devices/*; do
		[ -f "$d/idVendor" ] || continue
		echo "${d##*/} $(cat "$d/idVendor"):$(cat "$d/idProduct") $(cat "$d/speed" 2>/dev/null)M $(cat "$d/manufacturer" 2>/dev/null) $(cat "$d/product" 2>/dev/null)"
	done | sort
}
# Detailed USB tree (read-only, for the reader board work): where each device
# sits (bus-port path), its speed and driver, and how many ports every hub has
# (root hubs included). A snapshot goes to logs/usb-tree.log at boot and at
# every change, so plugging a stick into each port in turn maps the ports.
usb_tree() {
	echo "== $(cut -d' ' -f1 /proc/uptime)s $1"
	for d in $SYS/bus/usb/devices/*; do
		[ -f "$d/idVendor" ] || continue
		n=${d##*/}; mc=$(cat "$d/maxchild" 2>/dev/null)
		drv=$(for i in "$d"/$n:*; do [ -e "$i/driver" ] && basename "$(readlink "$i/driver")"; done 2>/dev/null | sort -u | tr '\n' ' ')
		printf '%-10s bus=%s port=%s %s:%s %sM usb%s class=%s' "$n" "$(cat "$d/busnum" 2>/dev/null)" "$(cat "$d/devpath" 2>/dev/null)" \
			"$(cat "$d/idVendor")" "$(cat "$d/idProduct")" "$(cat "$d/speed" 2>/dev/null)" "$(cat "$d/version" 2>/dev/null | tr -d ' ')" "$(cat "$d/bDeviceClass" 2>/dev/null)"
		[ "${mc:-0}" -gt 0 ] && printf ' HUB ports=%s' "$mc"
		printf ' drivers=[%s] "%s %s"\n' "${drv% }" "$(cat "$d/manufacturer" 2>/dev/null)" "$(cat "$d/product" 2>/dev/null)"
		if [ "${mc:-0}" -gt 0 ]; then        # each port of this hub: used or empty
			k=1; while [ $k -le $mc ]; do
				case $n in usb*) c=${n#usb}-$k ;; *) c=$n.$k ;; esac
				[ -e "$SYS/bus/usb/devices/$c" ] && st="-> $c" || st="empty"
				echo "             port $k: $st"; k=$((k + 1))
			done
		fi
	done
}
usb_watch() {
	t=$LOGD/usb-tree.log; [ -f "$t" ] && [ "$(stat -c %s "$t")" -gt 262144 ] && mv "$t" "$t.old"
	{ echo "==== boot: $(cat /etc/archgx-release 2>/dev/null), kernel $(uname -r)"; usb_tree "devices at boot"; } >> "$t"
	u=$LOGD/usb.log; [ -f "$u" ] && [ "$(stat -c %s "$u")" -gt 131072 ] && mv "$u" "$u.old"
	prev=$TMP/usb.prev; usb_list > $prev
	{ echo "$(cut -d' ' -f1 /proc/uptime)s ---- boot, devices present:"; sed 's/^/   /' $prev; } >> "$u"; sync
	while :; do
		sleep 0.5
		[ -f $TMP/usb_pause ] && continue
		usb_list > $TMP/usb.now
		if ! cmp -s $prev $TMP/usb.now; then
			t=$(cut -d' ' -f1 /proc/uptime)
			{ grep -vxF -f $prev $TMP/usb.now | sed "s/^/${t}s + /"; grep -vxF -f $TMP/usb.now $prev | sed "s/^/${t}s - /"; } >> "$u"
			sleep 1; usb_tree "after a change" >> $LOGD/usb-tree.log; sync
			mv $TMP/usb.now $prev
		fi
	done
}
usb_watch &

# ------------------------------------------------------- updates (GP2.4-beta8)
# Signed update files (archgx-<version>.gxu, made with archgx-sign) in
# updates/ on the SD card: copied there with WinSCP/SCP, or from a USB stick
# by the USB menu's import. gx-update checks the signature, builds the new
# system on the SD card (the running one is untouched), then writes it to the
# system partition from a copy of itself in RAM and restarts the console.
UPD_DIR=$ROM/updates
UPD_WORK=$ROM/.update                 # the new system while it's prepared
UPD_SEEN=$UPD_DIR/.offered            # files already offered at start
UPD_LOG=$LOGD/update.log
ulog() { echo "$(date '+%F %T') $*" >> $UPD_LOG; sync; }
cur_version() { sed 's/^ArchGX //' /etc/archgx-release 2>/dev/null; }

# after a restart: say how the last update went
update_result() {
	[ -f $UPD_WORK/result ] || { rm -rf $UPD_WORK; return; }
	set -- $(cat $UPD_WORK/result); r=$1; v=$2
	if [ "$r" = writing ] && [ "$v" = "$(cur_version)" ]; then r=ok; fi   # written; stopped before saying so
	case "$r" in
	ok)	ulog "now running $v"; log "update: now running $v"
		for f in "$UPD_DIR"/*.gxu; do                   # that version's file isn't needed any more
			[ -f "$f" ] && [ "$(/usr/bin/gx-update check "$f" 2>/dev/null | cut -d' ' -f2)" = "$v" ] && rm -f "$f"
		done
		status_show "Updated to $v" "Your games and saves are as you left them" 100 ""; sleep 3; status_close ;;
	*)	ulog "last update did not finish: $(cat $UPD_WORK/result)"
		show_error "The last update didn't finish" "Still running $(cur_version). Try installing it again" ;;
	esac
	rm -rf $UPD_WORK; sync
}

# "version<TAB>file" for every valid update file; bad ones are logged once
update_list() {
	for f in "$UPD_DIR"/*.gxu; do
		[ -f "$f" ] || continue
		if out=$(/usr/bin/gx-update check "$f" 2>/dev/null); then
			set -- $out; printf '%s\t%s\n' "$2" "$f"
		else
			m="$(basename "$f"): $(echo "$out" | sed 's/^error //')"
			grep -qxF "bad $m" $UPD_SEEN 2>/dev/null || { echo "bad $m" >> $UPD_SEEN; ulog "not installable: $m"; }
		fi
	done
}

# install one file: $1 = version, $2 = file. Returns only if it failed.
update_install() {
	v=$1; f=$2; t="Installing $v"
	ulog "installing $v from $(basename "$f") (running $(cur_version))"; log "update: installing $v"
	status_show "$t" "Checking the update..." 0 ""
	rm -rf $UPD_WORK; : > $TMP/upd.out
	/usr/bin/gx-update prepare "$f" $UPD_WORK > $TMP/upd.out 2>&1 &
	pid=$!
	while kill -0 $pid 2>/dev/null; do
		set -- $(grep '^progress' $TMP/upd.out | tail -1)
		[ "$2" = build ] && status "$t" "Building the new system (step 2 of 3)" $(($3 * 9 / 10)) ""
		sleep 0.5
	done
	wait $pid; rc=$?
	cat $TMP/upd.out | grep -v '^progress' >> $UPD_LOG
	if [ $rc -ne 0 ] || ! grep -q '^ready' $TMP/upd.out; then
		e=$(sed -n 's/^error //p' $TMP/upd.out | tail -1)
		rm -rf $UPD_WORK
		show_error "The update couldn't be installed" "${e:-Unknown problem}. Nothing was changed"; return 1
	fi
	# step 3: from RAM. The system partition being rewritten is the one running.
	status "$t" "Writing the system (step 3 of 3). Don't switch off" 90 ""
	cp /usr/bin/gx-update $TMP/gx-update-ram && chmod 755 $TMP/gx-update-ram; sync
	setsid $TMP/gx-update-ram apply $UPD_WORK > $TMP/upd-apply.out 2>&1 &
	pid=$!
	while kill -0 $pid 2>/dev/null; do                 # it restarts the console when done
		set -- $(grep '^progress' $TMP/upd-apply.out | tail -1)
		[ "$2" = write ] && status "$t" "Writing the system (step 3 of 3). Don't switch off" $((90 + $3 / 10)) ""
		sleep 0.3
	done
	grep -v '^progress' $TMP/upd-apply.out >> $UPD_LOG
	if grep -q '^done' $TMP/upd-apply.out; then          # written: it should have restarted already
		status "$t" "Restarting..." 100 ""; sync; reboot; while :; do sleep 60; done
	fi
	if grep -q '^failed' $UPD_WORK/result 2>/dev/null; then
		status_show "Writing the system failed" "Don't switch off: put the SD card in a PC and run the ArchGX installer" "" error
		while :; do sleep 60; done                       # nothing safe left to run
	fi
	e=$(sed -n 's/^error //p' $TMP/upd-apply.out | tail -1)
	rm -rf $UPD_WORK
	show_error "The update couldn't be installed" "${e:-Unknown problem}. Nothing was changed"; return 1
}

# at start / back in the library: offer a new update file once
update_offer() {
	for f in "$UPD_DIR"/*.gxu; do
		[ -f "$f" ] || continue
		k="$(basename "$f") $(stat -c %s "$f")"
		grep -qxF "$k" $UPD_SEEN 2>/dev/null && continue     # offered before (or bad)
		echo "$k" >> $UPD_SEEN; sync
		if ! out=$(/usr/bin/gx-update check "$f" 2>/dev/null); then
			ulog "not installable: $(basename "$f"): $(echo "$out" | sed 's/^error //')"; continue
		fi
		set -- $out; v=$2
		[ "$v" = "$(cur_version)" ] && continue
		if grep -qxF "$(basename "$f")" $TMP/upd-auto 2>/dev/null; then   # the check at start downloaded it
			update_ask "$v" "$f" "from GitHub"; return
		fi
		mb=$(( ($(stat -c %s "$f") + 524288) / 1048576 ))
		if [ "$(ask "$v is ready to install" "Signed by ArchGX · ${mb} MB · from the SD card. Your games and saves aren't changed" "Install now" "Later")" = 1 ]; then
			update_install "$v" "$f"
		fi
		return
	done
}

# ------------------------------------------------ online updates (GP2.4-beta21)
# The latest published GitHub release of ArchGX (pre-releases and drafts never
# count, so betas don't reach the public). A first line in
# ArchGX/update-url.txt on the SD card points the check somewhere else (tests):
# "owner/repo", a GitHub repository URL or a direct archgx-<version>.gxu link.
upd_source() { sed -n '1{s/\r//;s/^[[:space:]]*//;s/[[:space:]]*$//;p}' "$ROM/ArchGX/update-url.txt" 2>/dev/null; }
wifi_online() { /etc/gx-net.sh status 2>/dev/null | grep -q '^state=COMPLETED' && /etc/gx-net.sh status 2>/dev/null | grep -q '^ip=[0-9]'; }
set_setting() {                                  # $1 = key, $2 = value, in archgx-settings.cfg
	touch "$SETTINGS"; sed -i "/^$1=/d" "$SETTINGS"; echo "$1=$2" >> "$SETTINGS"; sync
}

# Settings > Updates > Check for updates
update_online() {
	if ! wifi_online; then
		show_error "WiFi isn't connected" "Connect in Settings > Network, then check again"; return
	fi
	src=$(upd_source); [ -n "$src" ] && ulog "online: checking $src (ArchGX/update-url.txt)"
	status_show "Checking for updates" "Asking GitHub for the latest ArchGX release..." "-" ""
	out=$(/usr/bin/gx-update online-check $src 2>&1); rc=$?
	status_close
	ulog "online: $(echo "$out" | tail -1)"
	set -- $(echo "$out" | tail -1)
	case "$rc:$1" in
	0:uptodate)
		ask "Up to date" "$(cur_version) is the newest version (latest release: ${2:-none})" "OK" > /dev/null; return ;;
	0:available) v=$2 ;;
	*)	show_error "Couldn't check for updates" "$(echo "$out" | sed -n 's/^error //p' | tail -1)"; return ;;
	esac
	t="Downloading $v"
	status_show "$t" "From GitHub. Your games and saves aren't changed" 0 ""
	: > $TMP/upd-get.out
	/usr/bin/gx-update online-get $src "$UPD_DIR" > $TMP/upd-get.out 2>&1 &
	pid=$!
	while kill -0 $pid 2>/dev/null; do
		set -- $(grep '^progress' $TMP/upd-get.out | tail -1)
		[ -n "$3" ] && status "$t" "From GitHub. Your games and saves aren't changed" "$3" ""
		sleep 0.5
	done
	wait $pid; rc=$?
	status_close
	grep -v '^progress' $TMP/upd-get.out >> $UPD_LOG
	line=$(grep '^downloaded' $TMP/upd-get.out | tail -1)
	if [ $rc -ne 0 ] || [ -z "$line" ]; then
		show_error "The download didn't finish" "$(sed -n 's/^error //p' $TMP/upd-get.out | tail -1)"; return
	fi
	set -- $line; f=$3
	echo "$(basename "$f") $(stat -c %s "$f")" >> $UPD_SEEN; sync   # offered here: not again at start
	update_ask "$v" "$f" "from GitHub"
}

# "<version> is available": $1 = version, $2 = file, $3 = where it came from
update_ask() {
	mb=$(( ($(stat -c %s "$2") + 524288) / 1048576 ))
	if [ "$(ask "$1 is available" "Signed by ArchGX, ${mb} MB, $3. Takes about a minute; don't switch off" "Install now" "Later")" = 1 ]; then
		update_install "$1" "$2"
	else
		ulog "kept $1 for later (Settings > Updates)"
	fi
}

# Settings > Updates > Check at start: once per boot, as soon as WiFi is up.
# Silent unless there's a newer release; the library then offers it.
update_autocheck() {
	[ "$(setting updcheck 0)" = 1 ] || return
	n=0
	until wifi_online; do
		sleep 10; n=$((n+1))
		[ "$(setting updcheck 0)" = 1 ] || return     # switched off meanwhile
	done
	sleep 3
	src=$(upd_source)
	out=$(/usr/bin/gx-update online-get $src "$UPD_DIR" 2>&1)
	echo "$out" | grep -v '^progress' | sed 's/^/online (at start): /' | while IFS= read -r l; do ulog "$l"; done
	if line=$(echo "$out" | grep '^downloaded'); then
		f=$(echo "$line" | cut -d' ' -f3)
		grep -qxF "$(basename "$f") $(stat -c %s "$f")" $UPD_SEEN 2>/dev/null && return   # offered before: Settings > Updates has it
		basename "$f" >> $TMP/upd-auto
		touch $TMP/upd-new
	fi
}

# Settings > Updates
update_menu() {
	mkdir -p "$UPD_DIR"
	while :; do
		list=$TMP/upd.list; update_list > $list
		set --; i=0
		while IFS='	' read -r v f; do
			[ $i -lt 6 ] || break
			if [ "$v" = "$(cur_version)" ]; then set -- "$@" "Reinstall $v"; else set -- "$@" "Install $v"; fi
			i=$((i+1))
		done < $list
		if [ "$(setting updcheck 0)" = 1 ]; then ac="Check at start: On"; else ac="Check at start: Off"; fi
		if [ $i -eq 0 ]; then sub="Installed: $(cur_version). No update files on the SD card"
		else sub="Installed: $(cur_version). Files ready in the updates folder:"; fi
		c=$(ask "Updates" "$sub" "$@" "Check for updates" "$ac" "Back")
		[ -n "$c" ] || return
		if [ "$c" -le $i ] 2>/dev/null; then
			line=$(sed -n "${c}p" $list)
			update_install "${line%%	*}" "${line#*	}"; return
		fi
		case $((c - i)) in
		1) update_online ;;
		2) if [ "$(setting updcheck 0)" = 1 ]; then set_setting updcheck 0; else set_setting updcheck 1; fi
		   log "update: check at start $(setting updcheck 0)" ;;
		*) return ;;
		esac
	done
}

# USB stick import: update files on the stick go to updates/ as well
usb_updates() {
	for f in "$USB_MNT"/*.gxu "$USB_MNT"/ArchGX/*.gxu "$USB_MNT"/ArchGX/updates/*.gxu; do
		[ -f "$f" ] || continue
		mkdir -p "$UPD_DIR"
		cp "$f" "$UPD_DIR/$(basename "$f").part" && mv "$UPD_DIR/$(basename "$f").part" "$UPD_DIR/$(basename "$f")" &&
			log "usb: update file $(basename "$f") copied"
	done
	for f in "$USB_MNT"/gxreader*.uf2 "$USB_MNT"/ArchGX/reader-fw/*.uf2 "$USB_MNT"/ArchGX/gxreader*.uf2; do   # GX Reader firmware
		[ -f "$f" ] || continue
		mkdir -p "$RFW_DIR"
		cp "$f" "$RFW_DIR/$(basename "$f").part" && mv "$RFW_DIR/$(basename "$f").part" "$RFW_DIR/$(basename "$f")" &&
			log "usb: reader firmware $(basename "$f") copied"
	done
	sync
}

# a USB stick was just plugged in ("__USB__:new:sdb1"): if it holds an update
# file for another version, offer it at once (the USB menu's import still
# works too). Reader firmware files on it are copied and offered as usual.
usb_peek() {
	dev=$1
	case $dev in *[0-9]) ;; *) sleep 1; [ -e /sys/block/$dev/${dev}1 ] && dev=${dev}1 ;; esac
	mkdir -p $USB_MNT; umount $USB_MNT 2>/dev/null
	t=0
	until with_timeout 15 mount -t vfat -o ro,shortname=mixed /dev/$dev $USB_MNT 2>/dev/null; do
		t=$((t + 1)); [ $t -ge 3 ] && { log "usb: new stick $dev: can't mount it, no update check"; return; }
		sleep 1
	done
	best=""; bv=""
	ls -t "$USB_MNT"/*.gxu "$USB_MNT"/ArchGX/*.gxu "$USB_MNT"/ArchGX/updates/*.gxu 2>/dev/null > $TMP/usb.gxu
	while IFS= read -r f; do
		[ -f "$f" ] || continue
		if ! out=$(/usr/bin/gx-update check "$f" 2>/dev/null); then
			log "usb: $(basename "$f") on the stick isn't a valid update: $(echo "$out" | sed 's/^error //')"; continue
		fi
		set -- $out; [ "$2" = "$(cur_version)" ] && continue
		best=$f; bv=$2; break                            # the newest file on the stick
	done < $TMP/usb.gxu
	dst=""
	if [ -n "$best" ]; then
		mkdir -p "$UPD_DIR"; dst="$UPD_DIR/$(basename "$best")"
		status_show "Copying $bv from the USB stick..." "" "-"
		if cp "$best" "$dst.part" && mv "$dst.part" "$dst"; then
			sync; echo "$(basename "$dst") $(stat -c %s "$dst")" >> $UPD_SEEN
			log "usb: update file $(basename "$dst") ($bv) copied from the new stick"
		else
			rm -f "$dst.part"; dst=""; log "usb: copying $(basename "$best") failed"
		fi
		status_close
	fi
	uf2=""
	for f in "$USB_MNT"/gxreader*.uf2 "$USB_MNT"/ArchGX/reader-fw/*.uf2 "$USB_MNT"/ArchGX/gxreader*.uf2; do
		[ -f "$f" ] || continue
		mkdir -p "$RFW_DIR"
		cp "$f" "$RFW_DIR/$(basename "$f").part" && mv "$RFW_DIR/$(basename "$f").part" "$RFW_DIR/$(basename "$f")" &&
			{ uf2=1; log "usb: reader firmware $(basename "$f") copied from the new stick"; }
	done
	usb_unmount
	if [ -n "$best" ] && [ -z "$dst" ]; then
		show_error "Couldn't copy the update" "Check the USB stick, or use Import in the USB menu"
	elif [ -n "$dst" ]; then
		mb=$(( ($(stat -c %s "$dst") + 524288) / 1048576 ))
		if [ "$(ask "$bv is on the USB stick" "Signed by ArchGX · ${mb} MB · now running $(cur_version). Your games and saves aren't changed" "Install now" "Later")" = 1 ]; then
			update_install "$bv" "$dst"
		else
			log "usb: $bv kept for later (Settings > Updates)"
		fi
	fi
	[ -n "$uf2" ] && reader_fw_offer
}

# ------------------------------------------- GX Reader firmware (GP2.4-beta12)
# .uf2 files in reader-fw/ on the SD card (WinSCP, or a USB stick's import).
# gx-reader-update restarts the board into the RP2350's ROM loader and copies
# the file onto it (see /usr/bin/gx-reader-update). Same tool over SSH.
RFW_DIR=$ROM/reader-fw
RFW_SEEN=$RFW_DIR/.offered
RFW=/usr/bin/gx-reader-update
rfw_installed() { set -- $(cat $RFW_BOARD 2>/dev/null); echo "$3"; }
rfw_rev() { set -- $(cat $RFW_BOARD 2>/dev/null); echo "$1"; }
# run gx-reader-update with the progress on screen: $@ = its arguments
reader_fw_run() {
	t="Updating the reader"
	log "reader fw: gx-reader-update $*"
	status_show "$t" "Starting..." 0 ""
	: > $TMP/rfw.out
	$RFW "$@" > $TMP/rfw.out 2>&1 &
	pid=$!
	while kill -0 $pid 2>/dev/null; do
		l=$(grep '^step' $TMP/rfw.out | tail -1)
		[ -n "$l" ] && { set -- $l; shift; p=$1; shift; status "$t" "$*" "$p" ""; }
		sleep 0.3
	done
	wait $pid
	rm -f $TMP/gxboard $TMP/tedkind                 # the board came back with a new firmware: ask it again
	v=$(sed -n 's/^done //p' $TMP/rfw.out | tail -1)
	if [ -n "$v" ]; then
		log "reader fw: now $v"
		status_show "Reader firmware updated" "Your GX Reader now runs $v" 100 ""; sleep 3; status_close; return 0
	fi
	e=$(sed -n 's/^error //p' $TMP/rfw.out | tail -1)
	show_error "The reader couldn't be updated" "${e:-Unknown problem}. See logs/reader-update.log"; return 1
}
# newest file for this board: "version file", or nothing
rfw_newest() { $RFW list 2>/dev/null | head -1; }
# at start / back in the library: offer a newer file once
reader_fw_offer() {
	[ -d "$RFW_DIR" ] && gx_board || return
	set -- $(rfw_newest); v=$1; f=$2
	[ -n "$f" ] || return
	k="$(basename "$f") $(stat -c %s "$f")"
	grep -qxF "$k" $RFW_SEEN 2>/dev/null && return
	echo "$k" >> $RFW_SEEN; sync
	have=$(rfw_installed)
	[ "$v" = "$have" ] && return
	awk -v a="${v%%-*}" -v b="${have%%-*}" 'BEGIN { split(a, x, "."); split(b, y, ".");
		for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 1 }' || return
	if [ "$(ask "Reader firmware $v is ready" "Rev $(rfw_rev) board, now ${have:-unknown}. Controllers pause for about 10 seconds" "Update now" "Later")" = 1 ]; then
		reader_fw_run -y "$f"
	fi
}
# Settings > Reader firmware
reader_fw_menu() {
	mkdir -p "$RFW_DIR"
	gx_board || { show_error "No GX Reader board found" "Reader firmware updates need the GX Reader board"; return; }
	have=$(rfw_installed); r=$(rfw_rev)
	list=$TMP/rfw.list; $RFW list > $list 2>/dev/null
	set --; i=0
	while read -r v f; do
		[ $i -lt 5 ] || break
		if [ "$v" = "$have" ]; then set -- "$@" "Reinstall $v"; else set -- "$@" "Install $v"; fi
		i=$((i+1))
	done < $list
	if [ $i -eq 0 ]; then
		show_error "No reader firmware files yet" "Copy gxreader_$(echo "$r" | tr AB ab).uf2 to \"reader-fw\" on the SD card (WinSCP), or import it from a USB stick"
		return
	fi
	c=$(ask "Reader firmware" "GX Reader Rev $r · installed ${have:-unknown}. Files in the reader-fw folder:" "$@" "Back")
	[ -n "$c" ] && [ "$c" -le $i ] 2>/dev/null || return
	line=$(sed -n "${c}p" $list)
	reader_fw_run -y "${line#* }"
}
# the board is waiting in the RP2350 loader (an update was cut short, or a
# blank board): flash it again. Never touches a loader while a reader is up,
# or one on another USB port than the board was seen on.
reader_fw_recover() {
	for d in "$SYS"/bus/usb/devices/*; do
		[ "$(cat "$d/idVendor" 2>/dev/null)" = 2e8a ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = 000f ] && break
		d=""
	done
	[ -n "$d" ] || return
	for x in "$SYS"/bus/usb/devices/*; do [ "$(cat "$x/idVendor" 2>/dev/null)" = $VID ] && return; done   # a reader is up: not ours
	set -- $(cat $RFW_BOARD 2>/dev/null)
	if [ -n "$1" ] && [ "$2" = "$(basename "$d")" ]; then
		log "reader fw: board waiting in its loader at $2: recovering"
		reader_fw_run recover
		return
	fi
	k="loader $(basename "$d")"
	grep -qxF "$k" $TMP/rfw.asked 2>/dev/null && return          # asked once per start
	echo "$k" >> $TMP/rfw.asked
	log "reader fw: an RP2350 loader at $(basename "$d") (board file: ${1:-none} ${2:-})"
	case "$(ask "The reader is waiting for firmware" "A GX Reader board is in update mode. Which board is it?" "Rev A" "Rev B" "Leave it")" in
	1) reader_fw_run recover A ;;
	2) reader_fw_run recover B ;;
	esac
}

# WiFi and SSH (GP2.4): off until switched on in Settings > Network
/etc/gx-net.sh daemon > /dev/null 2>&1 &
update_autocheck &                              # Settings > Updates > Check at start (off by default)

sweep_unfinished; sort_root; tidy_names
# cart in at power-on: play it straight away (reader ~2-5 s, dump file up to ~15 s)
t=0
while [ ! -f "$CART_FILE" ] && { [ $t -lt 8 ] || { [ $t -lt 20 ] && [ -n "$(reader_part)" ]; }; }; do
	sleep 1; t=$((t+1))
done
reader_fw_recover
[ -f "$CART_FILE" ] && play_cart
update_result
for p in check_firmware tgdumper-loading menu bte_fw_update_andrew; do
	pidof $p > /dev/null && log "WARNING: Hyperkin program $p is running"
done

fails=0
while :; do
	if [ -f "$CART_FILE" ]; then export PCE_LAUNCHER_CART=1; else unset PCE_LAUNCHER_CART; fi
	if [ -n "$ASK_GAME" ]; then export PCE_LAUNCHER_ASK="$ASK_GAME"; ASK_GAME=""; else unset PCE_LAUNCHER_ASK; fi
	fi_now=$(flash_tab_info)                        # GX Reader board: the Flash cart tab
	if [ -n "$fi_now" ]; then export PCE_LAUNCHER_FLASH="$fi_now"; else unset PCE_LAUNCHER_FLASH; fi
	if [ -n "$FLASH_TAB" ]; then export PCE_LAUNCHER_FLASHTAB=1; FLASH_TAB=""; else unset PCE_LAUNCHER_FLASHTAB; fi
	ed_now=$(ted_kind)                              # GX Reader board + Turbo EverDrive: the EverDrive tab
	if [ -n "$ed_now" ]; then export PCE_LAUNCHER_ED=$ed_now; else unset PCE_LAUNCHER_ED; fi
	if [ -n "$ED_TAB" ] && [ -n "$ed_now" ]; then export PCE_LAUNCHER_EDTAB=1 PCE_LAUNCHER_EDDIR="$ED_DIR"
	else unset PCE_LAUNCHER_EDTAB PCE_LAUNCHER_EDDIR; fi
	ED_TAB=""
	if gx_board; then export PCE_LAUNCHER_GXBOARD=1; else unset PCE_LAUNCHER_GXBOARD; fi
	rm -f $TMP/choice
	update_offer
	reader_fw_recover
	reader_fw_offer
	sort_root
	verify_library
	/usr/bin/pce-launcher "$GAMES" $TMP/choice >> $LOGD/launcher.log 2>&1
	rc=$?; sync; choice=$(head -1 $TMP/choice 2>/dev/null); how=$(sed -n 2p $TMP/choice 2>/dev/null)
	case "$rc:$choice" in
	0:__CART__|2:*)   play_cart; fails=0 ;;
	0:__RESTART__)    log "restart requested"; sync; reboot; exit 0 ;;
	0:__RETROARCH__)  run_retroarch_menu; fails=0 ;;
	0:__RIPCD__)      rip_cd; fails=0 ;;
	0:__USB__:report:*) report_job "${choice#__USB__:report:}"; fails=0 ;;
	0:__REPORT__)     report_job ""; fails=0 ;;
	0:__UPDATES__)    update_menu; fails=0 ;;
	0:__UPDNEW__)     fails=0 ;;                       # downloaded by the check at start: update_offer asks
	0:__READERFW__)   reader_fw_menu; fails=0 ;;
	0:__FLASH__:*)    flash_action "${choice#__FLASH__:}"; fails=0 ;;
	0:__ED__:*)       m=${choice#__ED__:}; ed_action "${m%%:*}" "${m#*:}"; fails=0 ;;
	0:__TOED__:*)     ed_put "${choice#__TOED__:}"; fails=0 ;;
	0:__ICFLASH__:new) log "icflash: USB Flash HuCard plugged in"
	                  [ "$(ask "USB Flash HuCard connected" "1 MB card. Writing erases it first" "Write a game" "Not now")" = 1 ] && ic_write; fails=0 ;;
	0:__ICFLASH__)    ic_write; fails=0 ;;
	0:__USB__:new:*)  usb_peek "${choice#__USB__:new:}"; fails=0 ;;
	0:__USB__:*)      m=${choice#__USB__:}; usb_job "${m%%:*}" "${m#*:}"; fails=0 ;;
	0:?*)             run_game "$choice" "$how"; fails=0 ;;
	*)              fails=$((fails+1)); log "picker exited ($rc)"; ensure_display
	                [ $fails -ge 5 ] && { log "picker keeps failing, waiting 10 s"; sleep 10; fails=0; } ;;
	esac
	sleep 1
done
