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

# ---------------------------------------------------------------------------
# Runtime state
#
# The watchdog keeps what it learns in tmpfs: how many rounds an interface has
# failed, when it may be restarted, and whether the user disconnected it on
# purpose. A reboot forgets all of it, which matches what Disconnect has always
# promised - temporary.
# ---------------------------------------------------------------------------
state_dir() { echo "${AWGSPLIT_STATE:-/var/run/awgsplit}"; }
state_file() { echo "$(state_dir)/$1"; }
state_init() { mkdir -p "$(state_dir)" 2>/dev/null || true; }

state_get() { cat "$(state_file "$1")" 2>/dev/null || true; }

state_get_num() {
	local v
	v=$(state_get "$1")
	case "$v" in
		''|*[!0-9]*) echo 0 ;;
		*) echo "$v" ;;
	esac
}

state_set_num() {
	state_init
	echo "$2" > "$(state_file "$1")" 2>/dev/null || true
}

# A deliberate disconnect must survive the watchdog: otherwise the recovery
# loop would bring back the tunnel the user just took down.
manual_mark() { state_init; : > "$(state_file "manual.$1")"; }
manual_clear() { rm -f "$(state_file "manual.$1")" 2>/dev/null || true; }
manual_down() { [ -f "$(state_file "manual.$1")" ]; }

# Forget everything about an interface that no longer exists.
state_forget() {
	rm -f "$(state_file "manual.$1")" "$(state_file "attempts.$1")" \
		"$(state_file "next.$1")" "$(state_file "probe_fail.$1")" \
		"$(state_file "dead.$1")" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Is the tunnel actually forwarding?
#
# A fresh handshake proves the peer is reachable; it does not prove that
# packets traverse the tunnel. The probe is the DNS server from the pasted
# file, which is inside the tunnel and already has a host route when lookups
# are tunnelled:
#
#   1. an ICMP echo sent out of the device (ping -I), which ignores the routing
#      table and therefore cannot leak through the WAN;
#   2. if ICMP is filtered, a DNS question to that server, but only when the
#      kernel route for the address really goes out of this interface.
#
# Return codes: 0 = passed, 1 = failed, 2 = nothing to probe with (the caller
# treats that as healthy, because handshake is all the information there is).
# ---------------------------------------------------------------------------
probe_target() {
	uci -q get "awgsplit.dns_$1.server" 2>/dev/null | awk 'NR==1 {print $1}'
}

probe_timeout() { uci -q get awgsplit.main.probe_timeout || echo 2; }
probe_fail_limit() { uci -q get awgsplit.main.probe_fail || echo 2; }

# Run nslookup with a wall-clock bound. Busybox nslookup has no timeout flag,
# and the watchdog cannot afford to sit on an unreachable resolver. Only the
# child started here is killed.
dns_reaches() {
	local server="$1" out flag pid n timeout
	state_init
	out=$(state_file "dnsprobe.$$")
	flag=$(state_file "dnsprobe.$$.done")
	rm -f "$out" "$flag"
	( nslookup probe.invalid "$server" >"$out" 2>&1; : > "$flag" ) &
	pid=$!
	timeout=$(probe_timeout)
	n=0
	while [ ! -f "$flag" ] && [ "$n" -lt "$timeout" ]; do
		sleep 1
		n=$((n + 1))
	done
	if [ ! -f "$flag" ]; then
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
		rm -f "$out" "$flag"
		return 1
	fi
	wait "$pid" 2>/dev/null || true
	# NXDOMAIN, REFUSED or a real answer all prove the question got there;
	# only silence means the path is broken.
	if [ -s "$out" ] && ! grep -qE 'timed out|no servers could be reached' "$out"; then
		rm -f "$out" "$flag"
		return 0
	fi
	rm -f "$out" "$flag"
	return 1
}

probe_ok() {
	local iface="$1" target timeout route
	target=$(probe_target "$iface")
	[ -n "$target" ] || return 2
	timeout=$(probe_timeout)

	if ping -I "$iface" -c 1 -W "$timeout" "$target" >/dev/null 2>&1; then
		return 0
	fi
	# The kernel needs to be told the family for an IPv6 resolver.
	case "$target" in
		*:*) route=$(ip -6 route get "$target" 2>/dev/null) ;;
		*)   route=$(ip route get "$target" 2>/dev/null) ;;
	esac
	if printf '%s\n' "$route" | grep -q "dev $iface"; then
		dns_reaches "$target" && return 0
		return 1
	fi
	# No ICMP answer and no route to test DNS over: an ICMP-filtered server
	# would look identical to a dead one, so do not punish it.
	return 2
}

# ---------------------------------------------------------------------------
# Endpoint names go stale when DNS changes. The proto handler resolves the
# endpoint on every ifup, and the watchdog uses these helpers to notice that a
# restart is worth doing now instead of waiting out its backoff.
# ---------------------------------------------------------------------------
is_ip() {
	case "$1" in
		'') return 1 ;;
		*:*) return 0 ;;
		*[!0-9.]*) return 1 ;;
		*) return 0 ;;
	esac
}

peer_section() {
	local s
	for s in $(uci -q show network 2>/dev/null | \
		sed -n "s/^network\.\([^.=]*\)=amneziawg_$1$/\1/p"); do
		echo "$s"
		return 0
	done
	return 1
}

current_endpoint() {
	awg show "$1" endpoints 2>/dev/null | awk 'NR == 1 {print $2}'
}

# "1.2.3.4:51820" and "[2001:db8::1]:51820" -> the address alone.
endpoint_address() {
	local ep="$1"
	ep=${ep%:*}
	ep=${ep#\[}
	ep=${ep%\]}
	echo "$ep"
}

# Resolve a name through the router's current resolver, bounded like dns_reaches.
resolve_host() {
	local host="$1" out flag pid n timeout
	state_init
	out=$(state_file "resolve.$$")
	flag=$(state_file "resolve.$$.done")
	rm -f "$out" "$flag"
	( nslookup "$host" >"$out" 2>&1; : > "$flag" ) &
	pid=$!
	timeout=$(probe_timeout)
	n=0
	while [ ! -f "$flag" ] && [ "$n" -lt "$timeout" ]; do
		sleep 1
		n=$((n + 1))
	done
	if [ ! -f "$flag" ]; then
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
		rm -f "$out" "$flag"
		return 1
	fi
	wait "$pid" 2>/dev/null || true
	# The first Address: line is the resolver itself, so take the last one.
	awk '/^Address:/ {a = $2} END {if (a != "") print a}' "$out"
	rm -f "$out" "$flag"
}
