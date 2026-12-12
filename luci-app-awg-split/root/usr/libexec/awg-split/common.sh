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

# Is there an uplink to come back to? A default route through the LAN's own
# bridge does not count: a router behind another router (or a VM that receives
# router advertisements on its LAN) has one, and waiting on it would keep a
# tunnel down while the WAN is really gone. Only a default route that comes in
# through anything other than the LAN bridge is an uplink.
wan_up() {
	local lan
	lan=$(uci -q get network.lan.device 2>/dev/null || true)
	if [ -z "$lan" ]; then
		lan=$(uci -q get network.lan.ifname 2>/dev/null | awk '{print $1}')
	fi
	[ -n "$lan" ] || lan=br-lan
	{ ip route show default 2>/dev/null; ip -6 route show default 2>/dev/null; } |
	awk -v lan="$lan" '
		{
			dev = ""; proto = ""
			for (i = 1; i <= NF; i++) {
				if ($i == "dev") dev = $(i + 1)
				if ($i == "proto") proto = $(i + 1)
			}
			if (dev != "" && !(dev == lan && proto == "ra")) ok = 1
		}
		END { exit !ok }'
}

# Health is the handshake age alone. That is the one signal a peer cannot fake
# by filtering ICMP, and a tunnel with a fresh handshake is alive by definition.
# It says nothing about whether packets get through: that is what probe_ok()
# below answers, and a tunnel counts as usable only when both agree.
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

# pbr decides "is this a tunnel?" with is_wg(), which only accepts a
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
		"$(state_file "dead.$1")" "$(state_file "rtt.$1")" \
		"$(state_file "restarts.$1")" 2>/dev/null || true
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
# and the watchdog cannot afford to sit on an unreachable resolver. The child is
# started in a subshell that writes a done marker; only that child is killed.
# The output file is left for the caller to read and remove.
nslookup_bounded() {
	local out="$1" host="$2" server="${3:-}" flag pid n timeout
	state_init
	flag="$out.done"
	rm -f "$out" "$flag"
	if [ -n "$server" ]; then
		( nslookup "$host" "$server" >"$out" 2>&1; : > "$flag" ) &
	else
		( nslookup "$host" >"$out" 2>&1; : > "$flag" ) &
	fi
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
	rm -f "$flag"
	return 0
}

dns_reaches() {
	local server="$1" out
	out=$(state_file "dnsprobe.$$")
	nslookup_bounded "$out" probe.invalid "$server" || return 1
	# NXDOMAIN, REFUSED or a real answer all prove the question got there;
	# only silence means the path is broken.
	if [ -s "$out" ] && ! grep -qE 'timed out|no servers could be reached' "$out"; then
		rm -f "$out"
		return 0
	fi
	rm -f "$out"
	return 1
}

probe_ok() {
	local iface="$1" target timeout route out rtt ms
	target=$(probe_target "$iface")
	[ -n "$target" ] || return 2
	timeout=$(probe_timeout)

	if out=$(ping -I "$iface" -c 1 -W "$timeout" "$target" 2>/dev/null); then
		# Round-trip time, kept for the page: it is the only number that says
		# one server is closer than the other. One decimal, because a tunnel
		# that is a few hundred microseconds away is a real measurement and
		# rounding it to 0 ms would make it disappear. 0 when the output does
		# not carry a time (a non-GNU ping).
		rtt=$(printf '%s\n' "$out" | sed -n 's/.*time=\([0-9][0-9.]*\).*/\1/p' | head -n 1)
		ms=0
		case "$rtt" in
			''|*[!0-9.]*) : ;;
			*) ms=$(printf '%.1f' "$rtt" 2>/dev/null || echo 0) ;;
		esac
		state_set_num "rtt.$iface" "$ms"
		return 0
	fi
	# The kernel needs to be told the family for an IPv6 resolver.
	case "$target" in
		*:*) route=$(ip -6 route get "$target" 2>/dev/null) ;;
		*)   route=$(ip route get "$target" 2>/dev/null) ;;
	esac
	if printf '%s\n' "$route" | grep -q "dev $iface"; then
		if dns_reaches "$target"; then
			# Answered, but ICMP is filtered: the latency is unknown, and a
			# stale number under a green row would be a lie.
			state_set_num "rtt.$iface" 0
			return 0
		fi
		state_set_num "rtt.$iface" 0
		return 1
	fi
	# No ICMP answer and no route to test DNS over: an ICMP-filtered server
	# would look identical to a dead one, so do not punish it. The latency is
	# unknown either way, so the number from the last ICMP answer goes with it.
	state_set_num "rtt.$iface" 0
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

# ---------------------------------------------------------------------------
# Endpoint names are resolved by the WAN, never by the tunnel.
#
# An AmneziaWG peer may name its server instead of giving an address, and the
# proto handler hands that name to awg, which resolves it through the system
# resolver - dnsmasq, which this app points inside the tunnel. Asking the
# tunnel's own resolver where the tunnel is, is circular: it cannot answer
# before the tunnel exists, and it goes stale the moment the address moves. A
# phone client resolves the endpoint with the system resolver first for exactly
# this reason, and that is the rule here: endpoint names are resolved against
# the WAN's resolvers only.
# ---------------------------------------------------------------------------

# The resolvers the WAN handed out. dnsmasq never writes those into
# /etc/resolv.conf (it points at itself), so its resolvfile is the source. A
# tunnel resolver is filtered out even if it shows up there.
upstream_resolvers() {
	local f s skip
	f=${AWGSPLIT_RESOLV_CONF:-}
	if [ -z "$f" ]; then
		f=$(uci -q get 'dhcp.@dnsmasq[0].resolvfile' 2>/dev/null || true)
	fi
	[ -n "$f" ] || f=/tmp/resolv.conf.d/resolv.conf.auto
	[ -f "$f" ] || f=/etc/resolv.conf
	[ -f "$f" ] || return 0
	skip=" $(uci -q get awgsplit.dns.server 2>/dev/null | tr '\n' ' ') "
	awk '/^[[:space:]]*nameserver/ {print $2}' "$f" | while read -r s; do
		case "$s" in
			''|127.*|::1|0.0.0.0) continue ;;
		esac
		case "$skip" in
			*" $s "*) continue ;;
		esac
		echo "$s"
	done | awk '!seen[$0]++'
}

# The address a query answered with, or nothing. The first Address: line is the
# resolver that answered, so only a line after Name: counts as an answer - a
# failed query (NXDOMAIN, timeout) must not come back as the resolver's address.
nslookup_answer() {
	awk '/^Name:/ {seen = 1} seen && /^Address:/ {a = $2; found = 1}
	     END {if (found) print a}' "$1"
}

# Every address the answer carries, not just the last one. A dual-stack name
# answers with an A and an AAAA record, and keeping only one of them routes
# half of that server's traffic around the tunnel. busybox prints the multi-
# answer form as "Address 1: <addr>", which is why this takes the last field.
nslookup_answers() {
	awk '/^Name:/ { seen = 1; next }
	     seen && /^Address/ { print $NF }' "$1" | awk '!seen[$0]++'
}

# The address an endpoint name currently has, asked of the WAN. Returns 1 when
# no upstream is known or none of them answers - the caller then leaves the
# tunnel alone, because "cannot resolve right now" is not "the address moved".
resolve_host() {
	local host="$1" out resolvers server answer
	resolvers=$(upstream_resolvers)
	out=$(state_file "resolve.$$")
	for server in $resolvers; do
		if nslookup_bounded "$out" "$host" "$server"; then
			answer=$(nslookup_answer "$out")
			if [ -n "$answer" ]; then
				rm -f "$out"
				echo "$answer"
				return 0
			fi
		fi
	done
	rm -f "$out"
	# A router with no WAN resolver at all (LAN only) still gets one chance
	# through the system resolver, which is not inside a tunnel when no tunnel
	# owns the lookups.
	if [ -n "$resolvers" ]; then
		return 1
	fi
	nslookup_bounded "$out" "$host" || { rm -f "$out"; return 1; }
	answer=$(nslookup_answer "$out")
	rm -f "$out"
	[ -n "$answer" ] || return 1
	echo "$answer"
}

# Every address a name has, asked the same way. The split list needs all of
# them: a name with an A and an AAAA record whose IPv4 address was dropped
# would send that half of its traffic around the tunnel.
resolve_hosts() {
	local host="$1" out resolvers server answers
	resolvers=$(upstream_resolvers)
	out=$(state_file "resolve.$$")
	for server in $resolvers; do
		if nslookup_bounded "$out" "$host" "$server"; then
			answers=$(nslookup_answers "$out")
			if [ -n "$answers" ]; then
				rm -f "$out"
				printf '%s\n' "$answers"
				return 0
			fi
		fi
	done
	rm -f "$out"
	if [ -n "$resolvers" ]; then
		return 1
	fi
	nslookup_bounded "$out" "$host" || { rm -f "$out"; return 1; }
	answers=$(nslookup_answers "$out")
	rm -f "$out"
	[ -n "$answers" ] || return 1
	printf '%s\n' "$answers"
}
