#!/bin/sh
# shellcheck disable=SC3043  # 'local' is part of busybox ash, which is what OpenWrt runs
# Send the router's own name lookups through the tunnel.
#
# Two halves, both needed:
#
#   1. dnsmasq has to ask a resolver that lives inside the tunnel. The
#      upstreams it inherits from the WAN lease are not reachable there, so they
#      are put out of the way (noresolv) while the connection's own servers are
#      used.
#   2. There has to be a route to that resolver through the tunnel.
#
# The second half is a plain host route and not a pbr policy, and that is not an
# optimisation: a policy marks the packet in netfilter *after* the first route
# lookup, so the source address has already been chosen (the WAN address, from
# the default route) and the server drops the query as coming from an address it
# does not know. A route on the tunnel device makes the kernel pick the tunnel's
# own address, which is what the server accepts.
#
# The route lives in /etc/config/network as a route section bound to the
# interface, so netifd installs it at boot and removes it when the tunnel goes
# down - the resolver is never pointed at a route that does not exist.
#
# The state follows the watchdog, not the Apply button: when no tunnel has a
# fresh handshake, what happens to lookups is decided by the failover choice.
# With fail_open=1 the resolver goes back to the WAN, exactly like the traffic;
# with fail_open=0 (the default, fail closed) it stays where it is and lookups
# fail instead of quietly resolving names over the internet. A leak-free setup
# must not turn into a DNS leak the moment the tunnel drops.
#
# Which servers: the DNS = line of the pasted file, kept per connection. A
# connection that carried none cannot carry lookups; the page says so instead
# of quietly leaving the router on the normal resolver.
#
# Usage: dns.sh --apply | --set 0|1
set -u

DNSMASQ='dhcp.@dnsmasq[0]'

# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. /usr/libexec/awg-split/common.sh

log() { logger -t awgsplit "$*"; }

# The same option the watchdog reads when it decides what traffic may do.
fail_open() { uci -q get awgsplit.main.fail_open || echo 0; }

# The servers the pasted file declared for one connection.
servers_of() {
	uci -q get "awgsplit.dns_$1.server" 2>/dev/null || true
}

# The first tunnel in the egress order with a fresh handshake - the same choice
# the watchdog makes for traffic, so lookups leave by the connection that is
# carrying everything else.
pick_egress() {
	local iface
	for iface in $(uci -q get awgsplit.rules.via 2>/dev/null || true); do
		# A tunnel the probe demoted must not receive the resolver just
		# because its handshake is fresh.
		if healthy "$iface" && [ ! -f "$(state_file "dead.$iface")" ]; then
			echo "$iface"
			return 0
		fi
	done
	return 1
}

# The first connection in the egress order whose file declared a DNS server,
# alive or not. Only used when the resolver has to stay inside a tunnel while
# every tunnel is down (fail closed): the route is installed by netifd as soon
# as that connection comes back, so a boot with slow tunnels does not leak
# lookups in the meantime.
dns_capable_egress() {
	local iface
	for iface in $(uci -q get awgsplit.rules.via 2>/dev/null || true); do
		if [ -n "$(servers_of "$iface")" ]; then
			echo "$iface"
			return 0
		fi
	done
	return 1
}

# A host route for one address, on the device netifd manages.
route_target() {
	case "$1" in
		*:*) echo "$1/128" ;;
		*)   echo "$1/32" ;;
	esac
}

kern_route_ok() {
	local iface="$1" server="$2"
	ip route get "$server" 2>/dev/null | grep -q "dev $iface"
}

route_sections() {
	uci -q show network 2>/dev/null \
		| sed -n 's/^network\.\(awgsplit_dns[0-9]*\)=route$/\1/p'
}

drop_route_sections() {
	local s
	for s in $(route_sections); do
		uci -q delete "network.$s"
	done
}

# Is the wanted state already installed, and still intact? The kernel route and
# dnsmasq's own server list are checked as well: netifd removes the route when
# the tunnel goes down, and a user may have edited the DNS page behind our back.
same() {
	local iface="$1" servers="$2" s have
	[ "$(uci -q get awgsplit.dns.iface 2>/dev/null || true)" = "$iface" ] || return 1
	[ "$(uci -q get awgsplit.dns.server 2>/dev/null || true)" = "$servers" ] || return 1
	[ "$(uci -q get "$DNSMASQ.noresolv" 2>/dev/null || true)" = '1' ] || return 1
	have=$(uci -q get "$DNSMASQ.server" 2>/dev/null || true)
	for s in $servers; do
		case " $have " in
			*" $s "*) : ;;
			*) return 1 ;;
		esac
		kern_route_ok "$iface" "$s" || return 1
	done
	return 0
}

# Put the resolver back the way it was. Restarts dnsmasq only when something was
# actually installed, so a watchdog round with no tunnel does not flush the
# resolver cache every thirty seconds.
restore() {
	local s prev
	[ -n "$(uci -q get awgsplit.dns 2>/dev/null || true)" ] || return 0

	for s in $(uci -q get awgsplit.dns.server 2>/dev/null || true); do
		uci -q del_list "$DNSMASQ.server=$s" 2>/dev/null || true
	done
	prev=$(uci -q get awgsplit.dns.prev_noresolv 2>/dev/null || true)
	if [ -n "$prev" ]; then
		uci set "$DNSMASQ.noresolv=$prev"
	else
		uci -q delete "$DNSMASQ.noresolv" 2>/dev/null || true
	fi
	uci commit dhcp

	drop_route_sections
	uci commit network
	uci -q delete awgsplit.dns 2>/dev/null || true
	uci commit awgsplit

	ubus call network reload >/dev/null 2>&1 || /etc/init.d/network reload >/dev/null 2>&1 || true
	/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
	log 'name lookups are back on the WAN'
}

install() {
	local iface="$1" servers="$2" s prev n=0
	if [ -z "$(uci -q get awgsplit.dns 2>/dev/null || true)" ]; then
		# Remember what the resolver looked like before this feature touched
		# it, so switching the option off restores the user's own setting.
		prev=$(uci -q get "$DNSMASQ.noresolv" 2>/dev/null || true)
		uci set awgsplit.dns=dns
		uci set "awgsplit.dns.prev_noresolv=$prev"
	fi
	# Replace, never append: the servers move with the connection.
	for s in $(uci -q get awgsplit.dns.server 2>/dev/null || true); do
		uci -q del_list "$DNSMASQ.server=$s" 2>/dev/null || true
	done
	uci -q delete awgsplit.dns.server 2>/dev/null || true
	for s in $servers; do
		uci add_list "$DNSMASQ.server=$s"
		uci add_list "awgsplit.dns.server=$s"
	done
	uci set "$DNSMASQ.noresolv=1"
	uci set "awgsplit.dns.iface=$iface"
	uci commit dhcp
	uci commit awgsplit

	# The route is what makes the kernel use the tunnel's address as the source.
	# A renamed section is enough: netifd owns the address and the device.
	drop_route_sections
	for s in $servers; do
		n=$((n + 1))
		uci set "network.awgsplit_dns$n=route"
		uci set "network.awgsplit_dns$n.interface=$iface"
		uci set "network.awgsplit_dns$n.target=$(route_target "$s")"
	done
	uci commit network

	ubus call network reload >/dev/null 2>&1 || /etc/init.d/network reload >/dev/null 2>&1 || true
	/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
	log "name lookups go through $iface ($servers)"
}

apply() {
	local want iface servers via
	want=$(uci -q get awgsplit.main.dns_tunnel 2>/dev/null || true)
	[ -n "$want" ] || want=1

	# The switch off is an explicit request: lookups belong to the normal
	# resolver, whatever fail-open says.
	if [ "$want" != '1' ]; then
		restore
		return 0
	fi

	iface=$(pick_egress || true)
	if [ -n "$iface" ]; then
		servers=$(servers_of "$iface")
		# A healthy connection whose file carried no DNS = line cannot carry
		# lookups; fall through and let the failover choice decide.
		if [ -n "$servers" ]; then
			if ! same "$iface" "$servers"; then
				install "$iface" "$servers"
			fi
			return 0
		fi
	fi

	via=$(uci -q get awgsplit.rules.via 2>/dev/null || true)
	if [ -z "$via" ]; then
		# No connection at all: there is nothing to protect, and a router that
		# cannot resolve names is down for every bit of its traffic.
		restore
		return 0
	fi
	if [ "$(fail_open)" = '1' ]; then
		# The user said traffic may use the WAN when every tunnel is down;
		# lookups follow it instead of failing for no reason.
		restore
		return 0
	fi

	# Fail closed: keep the resolver inside a tunnel. If it is not there yet
	# (first boot, or it had been returned to the WAN while fail-open was on),
	# point it at the first connection that has a DNS server. The route only
	# becomes active when that connection comes up, so lookups fail rather than
	# leak in the meantime - which is the same promise the policy makes for the
	# listed destinations.
	if [ -z "$(uci -q get awgsplit.dns 2>/dev/null || true)" ]; then
		iface=$(dns_capable_egress || true)
		if [ -n "$iface" ]; then
			servers=$(servers_of "$iface")
			install "$iface" "$servers"
		fi
		return 0
	fi

	log 'no tunnel; name lookups stay inside the tunnel (fail closed)'
	return 0
}

case "${1:-}" in
	--apply)
		apply
		;;
	--set)
		value=${2:-}
		case "$value" in
			0|1) : ;;
			*) echo 'usage: dns.sh --set 0|1' >&2; exit 2 ;;
		esac
		[ -f /etc/config/awgsplit ] || touch /etc/config/awgsplit
		uci -q get awgsplit.main >/dev/null 2>&1 || uci set awgsplit.main=global
		uci set "awgsplit.main.dns_tunnel=$value"
		uci commit awgsplit
		apply
		echo "ok dns_tunnel=$value"
		;;
	*)
		echo 'usage: dns.sh --apply | --set 0|1' >&2
		exit 2
		;;
esac

