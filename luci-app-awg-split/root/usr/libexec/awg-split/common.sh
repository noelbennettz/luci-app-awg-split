#!/bin/sh
# shellcheck disable=SC3043  # 'local' is part of busybox ash, which is what OpenWrt runs
# Sourced, never executed: the pieces that more than one helper needs.
#
# Two of them, and both are about answering one question the same way in every
# place that asks it: "is this tunnel alive?" and "does pbr know it may use
# this interface at all?".

# Seconds between watchdog rounds.
interval() { uci -q get awgsplit.main.probe_interval || echo 30; }

# How old a handshake may be before the tunnel counts as dead. 180 s is the
# default; it is configurable so a test can shorten it instead of waiting three
# minutes for a broken tunnel to be noticed.
stale_limit() {
	local limit
	limit=$(uci -q get awgsplit.main.probe_stale || echo 180)
	[ "$limit" -lt "$(( $(interval) * 3 ))" ] && limit=$(( $(interval) * 3 ))
	echo "$limit"
}

# Health is the handshake age alone. That is the one signal a peer cannot fake
# by filtering ICMP, and a tunnel with a fresh handshake is alive by definition.
# A stronger end-to-end probe (HTTP through the tunnel) is deliberately not part
# of this version, so a tunnel that handshakes but forwards nothing is not
# detected yet.
healthy() {
	local iface="$1" hs age
	[ "$(ubus call "network.interface.$iface" status 2>/dev/null \
		| jsonfilter -e '@.up' 2>/dev/null)" = "true" ] || return 1
	hs=$(awg show "$iface" latest-handshakes 2>/dev/null | awk 'NR==1 {print $2}')
	case "$hs" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ "$hs" -gt 0 ] || return 1
	age=$(( $(date +%s) - hs ))
	[ "$age" -lt "$(stale_limit)" ]
}

# pbr 1.2.2 decides "is this a tunnel?" with is_wg(), which only accepts a
# protocol whose name starts with "wireguard". An amneziawg interface is
# therefore unknown, and a policy that names one is rejected. Every awg
# interface is added to the supported_interface whitelist, rebuilt from scratch
# so a removed interface does not linger. Called by every helper that can add,
# remove or point a policy at an interface: a tunnel added after the last Apply
# would otherwise be rejected the moment the watchdog fails over to it.
sync_supported_ifaces() {
	local i
	uci -q delete pbr.config.supported_interface 2>/dev/null || true
	for i in $(uci show network | sed -n "s/^network\.\([^.=]*\)\.proto='amneziawg'$/\1/p"); do
		uci add_list "pbr.config.supported_interface=$i"
	done
	uci commit pbr
}
