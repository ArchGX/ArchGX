#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# gx-udhcpc.sh - BusyBox udhcpc event script for ArchGX networking.
# /etc/resolv.conf is a link to /tmp/resolv.conf on the console.
case "$1" in
deconfig)
	ip addr flush dev "$interface" 2>/dev/null
	ip link set "$interface" up 2>/dev/null ;;
bound|renew)
	ip addr flush dev "$interface" 2>/dev/null
	ip addr add "$ip/${mask:-24}" ${broadcast:+broadcast $broadcast} dev "$interface"
	if [ -n "$router" ]; then
		while ip route del default dev "$interface" 2>/dev/null; do :; done
		for r in $router; do ip route add default via "$r" dev "$interface"; break; done
	fi
	: > /tmp/resolv.conf
	[ -n "$domain" ] && echo "search $domain" >> /tmp/resolv.conf
	for d in $dns; do echo "nameserver $d" >> /tmp/resolv.conf; done
	echo "$(cut -d' ' -f1 /proc/uptime)s dhcp: $interface $ip via ${router:-none}" >> /userdata/rom/logs/net.log 2>/dev/null ;;
esac
exit 0
