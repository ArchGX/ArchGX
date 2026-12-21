#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# gx-net.sh - WiFi and SSH for ArchGX (GP2.4).
#
#   gx-net.sh daemon        started by gx-start: brings WiFi/SSH up as set, and
#                           starts WiFi whenever a supported dongle is plugged in
#   gx-net.sh status        key=value lines for the Settings screen
#   gx-net.sh scan          networks: signal<TAB>flags<TAB>ssid, strongest first
#   gx-net.sh connect       join $GXNET_SSID with $GXNET_PSK (empty = open network)
#   gx-net.sh wifi on|off
#   gx-net.sh ssh on|off|newpass
#   gx-net.sh country XX    two-letter country for the WiFi channels (default US;
#                           the driver takes it when it loads, i.e. next start)
# Changes run one at a time (lock); the Settings screen starts them in the
# background and shows busy=1 from status meanwhile.
#
# The stock kernel has no WiFi support built in. Our modules for it (built for
# the same 4.4.159 kernel, see scripts/build-net.sh) are loaded only while WiFi
# is on. If the console ever stops while loading them, WiFi is switched off at
# the next start, so a bad module can't cause a boot loop.

MOD=/usr/lib/archgx/modules
D=/userdata/archgx/net            # data partition: settings, saved network
SSHD=/userdata/archgx/ssh
CFG=$D/net.cfg
WPA_CONF=$D/wpa.conf
RUN=/tmp/gx/net
CTRL=$RUN/wpa
LOG=/userdata/rom/logs/net.log
DB=/usr/bin/dropbearmulti
mkdir -p $D $SSHD $RUN 2>/dev/null
chmod 700 $SSHD 2>/dev/null

# Daemons started under the lock get "9>&-" so they don't inherit (and keep
# holding) it.
lock() { exec 9> $RUN/lock; flock 9; }
busy() { ! flock -n $RUN/lock true 2>/dev/null; }
country() { c=$(get country); echo "${c:-US}"; }

log() { echo "$(cut -d' ' -f1 /proc/uptime)s $*" >> $LOG 2>/dev/null; }
get() { sed -n "s/^$1=//p" $CFG 2>/dev/null | tail -1; }
put() {
	{ grep -v "^$1=" $CFG 2>/dev/null; echo "$1=$2"; } > $CFG.new && mv $CFG.new $CFG; sync
}

iface() {                         # the first wireless interface, if any
	for n in /sys/class/net/*; do
		[ -e "$n/wireless" ] || [ -e "$n/phy80211" ] || continue
		echo "${n##*/}"; return
	done
}

modules_up() {
	grep -q '^8821au ' /proc/modules && return 0
	if [ -f $D/loading ]; then
		log "WiFi modules did not finish loading last time: WiFi switched off"
		rm -f $D/loading; put wifi 0; return 1
	fi
	touch $D/loading; sync
	grep -q '^cfg80211 ' /proc/modules || insmod $MOD/cfg80211.ko 2>> $LOG || { rm -f $D/loading; sync; log "cfg80211 failed to load"; return 1; }
	# Realtek's own channel tables for the chosen country (the kernel has no
	# regulatory database, so the OS default would be the restrictive "world")
	insmod $MOD/8821au.ko rtw_power_mgnt=0 rtw_regd_src=0 rtw_country_code="$(country)" 2>> $LOG ||
		{ rm -f $D/loading; sync; log "8821au failed to load"; return 1; }
	rm -f $D/loading; sync
	log "WiFi modules loaded (country $(country))"
}

running() { [ -f $RUN/$1.pid ] && kill -0 "$(cat $RUN/$1.pid)" 2>/dev/null; }

dhcp_up() {
	running dhcp || udhcpc -b -S -i "$1" -s /etc/gx-udhcpc.sh -p $RUN/dhcp.pid -t 0 -T 3 -A 5 > /dev/null 2>&1 9>&-
}

# Start wpa_supplicant. It runs in the background rather than with -B: -B only
# returns once the Realtek driver has answered wpa_supplicant's start-up
# requests, which took minutes in beta1 and never came in beta5, and the lock
# was held all that time ("Working..." for ever). Now we wait 20 s at most; if
# it isn't ready by then, the daemon finishes the job when it is (wpa_ready).
# wpa_supplicant brings the interface up itself (no "ip link set up" first) and
# logs in detail (-d) until it is ready, so wpa.log shows where a start stops.
wpa_up() {
	i=$(iface); [ -n "$i" ] || return 1
	if running wpa; then
		if [ -S $CTRL/$i ]; then wcli reconnect > /dev/null; dhcp_up "$i"; else log "wpa_supplicant still starting"; fi
		return 0
	fi
	[ -f $WPA_CONF ] || printf 'ctrl_interface=%s\nupdate_config=1\n' $CTRL > $WPA_CONF
	w=/userdata/rom/logs/wpa.log; [ -f $w ] && [ "$(stat -c %s $w)" -gt 262144 ] && mv $w $w.old
	rm -f $RUN/wpa.ready $RUN/reconf
	log "starting wpa_supplicant on $i"
	wpa_supplicant -d -t -f $w -i "$i" -D nl80211 -c $WPA_CONF -C $CTRL > /dev/null 2>&1 9>&- &
	echo $! > $RUN/wpa.pid
	n=0; while [ ! -S $CTRL/$i ] && [ $n -lt 20 ] && running wpa; do sleep 1; n=$((n+1)); done
	if ! running wpa; then rm -f $RUN/wpa.pid; log "wpa_supplicant stopped (see wpa.log)"; return 1; fi
	if [ ! -S $CTRL/$i ]; then log "wpa_supplicant still starting after 20 s: waiting for the WiFi adapter"; return 0; fi
	wpa_ready "$i"
}

# wpa_supplicant has finished starting (its control socket exists)
wpa_ready() {
	touch $RUN/wpa.ready
	wcli log_level INFO > /dev/null
	if [ "$(get wifi)" = 1 ]; then
		[ -f $RUN/reconf ] && { wcli reconfigure > /dev/null; wcli reconnect > /dev/null; rm -f $RUN/reconf; }
		dhcp_up "$1"
		log "WiFi up on $1"
	else
		wcli disconnect > /dev/null; log "wpa_supplicant ready (WiFi is off)"
	fi
}

# WiFi off: disconnect and drop the address. The interface itself stays up:
# taking it down can hang inside the Realtek driver (seen in beta1).
wpa_down() {
	[ -n "$(iface)" ] && running wpa && wcli disconnect > /dev/null
	[ -f $RUN/dhcp.pid ] && kill "$(cat $RUN/dhcp.pid)" 2>/dev/null; rm -f $RUN/dhcp.pid
	i=$(iface); [ -n "$i" ] && ip addr flush dev "$i" 2>/dev/null
	: > /tmp/resolv.conf
}

ssh_up() {
	[ -f $RUN/ssh.pid ] && kill -0 "$(cat $RUN/ssh.pid)" 2>/dev/null && return 0
	[ -s $SSHD/password ] || newpass
	[ -f $SSHD/ed25519_host_key ] || $DB dropbearkey -t ed25519 -f $SSHD/ed25519_host_key > /dev/null 2>&1
	$DB dropbear -r $SSHD/ed25519_host_key -P $RUN/ssh.pid -p 22 >> $LOG 2>&1 9>&- && log "SSH on"
}

ssh_down() { [ -f $RUN/ssh.pid ] && kill "$(cat $RUN/ssh.pid)" 2>/dev/null; rm -f $RUN/ssh.pid; }

newpass() {                       # 8 easy-to-read characters: xxxx-xxxx
	p=$(tr -dc 'abcdefghjkmnpqrstuvwxyz23456789' < /dev/urandom 2>/dev/null | head -c 8)
	[ ${#p} -eq 8 ] || p=$(date +%s%N | md5sum | cut -c1-8)
	echo "${p%????}-${p#????}" > $SSHD/password; chmod 600 $SSHD/password; sync
}

# run a command for at most $1 seconds: a stuck WiFi driver must never hang the
# Network screen (GP2.4-beta22). Output passes through; 124 on timeout.
tmo() {
	tw=$1; shift
	"$@" & tp=$!; tn=0
	while kill -0 $tp 2>/dev/null; do
		[ $tn -ge $((tw * 10)) ] && { kill -9 $tp 2>/dev/null; log "no answer after ${tw}s: $*"; return 124; }
		sleep 0.1; tn=$((tn + 1))
	done
	wait $tp
}
wcli() { tmo 8 wpa_cli -p $CTRL -i "$(iface)" "$@" 2>/dev/null; }

# Start wpa_supplicant afresh with the saved settings: the same as unplugging and
# re-plugging the adapter, which always joined when changing the settings of the
# running wpa_supplicant didn't (GP2.4-beta21 and earlier: the Network screen hung
# after "Connect" until the adapter was re-plugged).
wpa_restart() {
	if running wpa; then
		p=$(cat $RUN/wpa.pid); kill "$p" 2>/dev/null
		n=0; while kill -0 "$p" 2>/dev/null && [ $n -lt 50 ]; do sleep 0.1; n=$((n+1)); done
		kill -0 "$p" 2>/dev/null && { kill -9 "$p" 2>/dev/null; log "wpa_supplicant had to be stopped hard"; }
	fi
	rm -f $RUN/wpa.pid $RUN/wpa.ready $RUN/reconf
	i=$(iface); [ -n "$i" ] && rm -f "$CTRL/$i"
	[ -f $RUN/dhcp.pid ] && kill "$(cat $RUN/dhcp.pid)" 2>/dev/null; rm -f $RUN/dhcp.pid
	wpa_up
}

case "$1" in
daemon)
	[ -f $RUN/daemon.pid ] && kill -0 "$(cat $RUN/daemon.pid)" 2>/dev/null && exit 0
	echo $$ > $RUN/daemon.pid
	[ "$(get ssh)" = 1 ] && ssh_up
	while :; do
		i=$(iface)
		if [ -n "$i" ] && running wpa && [ ! -f $RUN/wpa.ready ] && [ -S $CTRL/$i ] && flock -n $RUN/lock true; then
			lock; log "wpa_supplicant finished starting"; wpa_ready "$i"; exec 9>&-
		fi
		if [ -f $RUN/joining ] && flock -n $RUN/lock true; then
			st=$(wcli status | sed -n 's/^wpa_state=//p')
			if [ "$st" = COMPLETED ]; then
				rm -f $RUN/joining $RUN/joining.retried; log "joined"
			elif [ $(( $(date +%s) - $(cat $RUN/joining 2>/dev/null || echo 0) )) -ge 45 ]; then
				if [ -f $RUN/joining.retried ]; then
					rm -f $RUN/joining $RUN/joining.retried; log "still not joined (state ${st:-none}): check the password"
				else
					touch $RUN/joining.retried; date +%s > $RUN/joining
					lock; log "not joined after 45 s (state ${st:-none}): restarting wpa_supplicant once more"; wpa_restart; exec 9>&-
				fi
			fi
		fi
		if [ "$(get wifi)" = 1 ] && flock -n $RUN/lock true; then
			# a supported dongle present (vendor:product in the driver's list)?
			if ! grep -q '^8821au ' /proc/modules; then
				for d in /sys/bus/usb/devices/*; do
					[ -f "$d/idVendor" ] || continue
					id="usb:v$(tr a-f A-F < $d/idVendor)p$(tr a-f A-F < $d/idProduct)"
					grep -qi "^$id" /usr/share/archgx/wifi-ids.txt 2>/dev/null && { modules_up; break; }
				done
			fi
			[ -n "$(iface)" ] && ! running wpa && { lock; [ "$(get wifi)" = 1 ] && wpa_up; exec 9>&-; }
		fi
		sleep 3
	done ;;
status)
	i=$(iface)
	echo "wifi=$(get wifi)"
	echo "busy=$(busy && echo 1 || echo 0)"
	echo "country=$(country)"
	echo "adapter=$([ -n "$i" ] && echo yes || echo no)"
	running wpa && [ -n "$i" ] && [ ! -S $CTRL/$i ] && echo "wpa=starting"
	if [ -n "$i" ] && [ -S $CTRL/$i ]; then
		wcli status | sed -n 's/^wpa_state=/state=/p; s/^ssid=/ssid=/p'
	fi
	[ -n "$i" ] && echo "ip=$(ip -4 addr show "$i" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1)"
	echo "ssh=$(get ssh)"
	[ "$(get ssh)" = 1 ] && echo "sshpass=$(cat $SSHD/password 2>/dev/null)" ;;
scan)
	wcli scan > /dev/null; sleep 4
	wcli scan_results | sed 1d | awk -F '\t' '$5 != "" { print $3 "\t" $4 "\t" $5 }' | sort -t "$(printf '\t')" -k1,1nr |
		awk -F '\t' '!seen[$3]++' | head -20 ;;
connect)
	[ -n "$GXNET_SSID" ] || exit 1
	lock
	hex=$(printf %s "$GXNET_SSID" | hexdump -v -e '/1 "%02x"')
	{
		printf 'ctrl_interface=%s\nupdate_config=1\n\nnetwork={\n\tssid=%s\n\tscan_ssid=1\n' $CTRL "$hex"
		if [ -n "$GXNET_PSK" ]; then printf '\tpsk="%s"\n' "$GXNET_PSK"; else printf '\tkey_mgmt=NONE\n'; fi
		printf '}\n'
	} > $WPA_CONF.new && chmod 600 $WPA_CONF.new && mv $WPA_CONF.new $WPA_CONF; sync
	log "joining \"$GXNET_SSID\" (restarting wpa_supplicant with the new network)"
	rm -f $RUN/joining.retried; date +%s > $RUN/joining
	wpa_restart ;;
wifi)
	lock
	if [ "$2" = on ]; then put wifi 1; modules_up && wpa_up
	else put wifi 0; rm -f $RUN/joining $RUN/joining.retried; wpa_down; log "WiFi off"; fi ;;
country)
	lock
	case "$2" in [A-Z][A-Z]) put country "$2"; log "country $2 (WiFi channels change at the next start)" ;; esac ;;
ssh)
	lock
	case "$2" in
	on) put ssh 1; ssh_up ;;
	off) put ssh 0; ssh_down; log "SSH off" ;;
	newpass) newpass; log "new SSH password" ;;
	esac ;;
*) echo "usage: $0 daemon|status|scan|connect|wifi on|off|ssh on|off|newpass|country XX" >&2; exit 1 ;;
esac
