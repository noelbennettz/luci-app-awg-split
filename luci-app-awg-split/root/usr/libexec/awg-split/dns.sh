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
# fresh handshake, what happens to lookups is decided by awgsplit.main.dns_fallback,
# and never by the traffic fallback (fail_open): those are two different promises.
# With the DNS fallback on, the resolver goes back to the WAN, exactly like the
# traffic. With it off (the default), lookups stay where they are and fail
# rather than quietly resolving names over the internet; a connection that never
# declared a DNS server at all leaves the router answering nothing but the
# endpoint names it has to resolve itself. A leak-free setup must not turn into a
# DNS leak the moment the tunnel drops, and a user who wants lookups to follow
# the traffic can say so with one switch.
#
# Which servers: the DNS = line of the pasted file, kept per connection. A
# connection that carried none cannot carry lookups; the page says so instead
# of quietly leaving the router on the normal resolver.
#
# One exception, and it is the rule a phone client follows as well: a server
# whose endpoint is a *name* must have that name resolved by the WAN. Asking the
# tunnel's resolver where the tunnel is would be circular - it cannot answer
# before the tunnel exists, and it goes stale the moment the address moves. So
# every endpoint hostname gets a per-domain forwarder to the WAN resolvers,
# which dnsmasq keeps honouring while noresolv is in effect.
#
# Usage: dns.sh --apply | --sync-endpoints | --set 0|1 | --set-fallback 0|1
set -u

DNSMASQ='dhcp.@dnsmasq[0]'

LIB=${AWGSPLIT_DIR:-/usr/libexec/awg-split}
# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. "$LIB/common.sh"

log() { logger -t awgsplit "$*"; }

# ---------------------------------------------------------------------------
# Restarting the resolver is the one step that can take the whole LAN offline.
#
# dnsmasq is told to stop using the servers the WAN handed out (noresolv=1) and
# to ask the tunnel's resolver instead. If it then fails to start - a forwarder
# it cannot parse, a server list it rejects - every client behind the router
# loses name resolution, and the page that caused it has already returned. So
# the restart is checked, and the caller puts back what it wrote when the daemon
# did not come back.
#
# "Did not come back" is only a failure when it was running before: a router
# that uses a different resolver never had a dnsmasq to break.
# ---------------------------------------------------------------------------
DNSMASQ_INIT=${DNSMASQ_INIT:-/etc/init.d/dnsmasq}

dnsmasq_alive() {
	# Without pgrep there is no way to tell here; assume the daemon is fine and
	# leave it to procd's respawn rather than reverting a change that worked.
	command -v pgrep >/dev/null 2>&1 || return 0
	pgrep -x dnsmasq >/dev/null 2>&1
}

restart_dnsmasq() {
	local was=0
	[ -x "$DNSMASQ_INIT" ] || return 0
	dnsmasq_alive && was=1
	"$DNSMASQ_INIT" restart >/dev/null 2>&1 || true
	sleep 1
	dnsmasq_alive && return 0
	[ "$was" = 1 ] || return 0
	log 'dnsmasq did not come back after the restart'
	return 1
}

# Whether lookups may leave for the normal resolver when no tunnel can answer
# them. Off by default: a resolver that quietly asks the internet because the
# tunnel dropped is a DNS leak, and that is the one thing this option exists to
# prevent. It is separate from fail_open, which is about traffic: a user may
# want traffic to fall back and name lookups not to, or the other way round.
fallback() { uci -q get awgsplit.main.dns_fallback || echo 0; }

# No kernel route can be checked here - by design there is none - so the check
# is the absence of a default server plus the forwarders being current.
same_blocked() {
	local s have
	[ "$(uci -q get awgsplit.dns.blocked 2>/dev/null || true)" = '1' ] || return 1
	[ "$(uci -q get "$DNSMASQ.noresolv" 2>/dev/null || true)" = '1' ] || return 1
	[ -z "$(uci -q get awgsplit.dns.server 2>/dev/null || true)" ] || return 1
	[ "$(uci -q get awgsplit.dns.epserver 2>/dev/null || true)" = "$(endpoint_rules)" ] || return 1
	[ -z "$(route_sections)" ] || return 1
	have=$(uci -q get "$DNSMASQ.server" 2>/dev/null || true)
	for s in $(uci -q get awgsplit.dns.epserver 2>/dev/null || true); do
		case " $have " in
			*" $s "*) : ;;
			*) return 1 ;;
		esac
	done
	return 0
}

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

# Endpoint hostnames of every configured connection. The egress order comes
# first so the installed rules are stable, and connections outside it are
# included because a tunnel resolves its own endpoint at ifup whether or not the
# policy points at it yet (add.sh brings a new one up before Apply).
endpoint_hosts() {
	local iface sec host
	{
		uci -q get awgsplit.rules.via 2>/dev/null || true
		uci -q show network 2>/dev/null \
			| sed -n "s/^network\.\([^.=]*\)\.proto='amneziawg'$/\1/p"
	} | awk '!seen[$0]++' | while read -r iface; do
		sec=$(peer_section "$iface" 2>/dev/null || true)
		[ -n "$sec" ] || continue
		host=$(uci -q get "network.$sec.endpoint_host" 2>/dev/null || true)
		[ -n "$host" ] || continue
		# An address is used as written; only a name needs a forwarder.
		is_ip "$host" && continue
		echo "$host"
	done | awk '!seen[$0]++'
}

# dnsmasq keeps honouring a per-domain forwarder even with noresolv=1, which is
# what makes the endpoint name resolvable while lookups are tunnelled. The
# tunnel resolver usually knows nothing about the server's name and cannot be
# asked before the tunnel exists, so this rule sends exactly those questions to
# the WAN - the same thing a phone client does by resolving the endpoint with
# its system resolver before connecting.
#
# The value is the argument dnsmasq wants (/name/upstream), not the whole line:
# OpenWrt's init script already writes "server=" in front of every list member.
endpoint_rules() {
	local host upstream
	for host in $(endpoint_hosts); do
		for upstream in $(upstream_resolvers | head -3); do
			echo "/$host/$upstream"
		done
	done
}

# Replace the forwarders with the ones the current connections need. Adding is
# conditional and the tracked list is rebuilt from what is wanted, not from what
# this run added: the watchdog and the page can call this at the same time, and
# the list must converge instead of growing a duplicate per overlapping run.
# The wanted set is an argument so a caller dnsmasq refused can put the previous
# set back.
write_endpoint_rules() {
	local rule have wanted="${1:-}"
	for rule in $(uci -q get awgsplit.dns.epserver 2>/dev/null || true); do
		uci -q del_list "$DNSMASQ.server=$rule" 2>/dev/null || true
	done
	uci -q delete awgsplit.dns.epserver 2>/dev/null || true
	have=$(uci -q get "$DNSMASQ.server" 2>/dev/null || true)
	for rule in $wanted; do
		case " $have " in
			*" $rule "*) : ;;
			*) uci add_list "$DNSMASQ.server=$rule" ;;
		esac
	done
	for rule in $wanted; do
		uci add_list "awgsplit.dns.epserver=$rule"
	done
}

sync_endpoint_rules() {
	write_endpoint_rules "$(endpoint_rules)"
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
	[ "$(uci -q get awgsplit.dns.blocked 2>/dev/null || true)" != '1' ] || return 1
	[ "$(uci -q get "$DNSMASQ.noresolv" 2>/dev/null || true)" = '1' ] || return 1
	have=$(uci -q get "$DNSMASQ.server" 2>/dev/null || true)
	for s in $servers; do
		case " $have " in
			*" $s "*) : ;;
			*) return 1 ;;
		esac
		kern_route_ok "$iface" "$s" || return 1
	done
	# The endpoint forwarders belong to the installed state too: a connection
	# added since the last switch must not have to wait for one to become
	# resolvable.
	[ "$(uci -q get awgsplit.dns.epserver 2>/dev/null || true)" = "$(endpoint_rules)" ] || return 1
	for s in $(uci -q get awgsplit.dns.epserver 2>/dev/null || true); do
		case " $have " in
			*" $s "*) : ;;
			*) return 1 ;;
		esac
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
	# If putting that value back would leave dnsmasq with noresolv=1 and no
	# server at all, the recorded value came from our own earlier state rather
	# than from the user: hand the lease resolvers back instead of leaving a
	# resolver that answers nothing.
	if [ "$prev" = '1' ] && \
		[ -z "$(uci -q get "$DNSMASQ.server" 2>/dev/null || true)" ]; then
		prev=''
	fi
	if [ -n "$prev" ]; then
		uci set "$DNSMASQ.noresolv=$prev"
	else
		uci -q delete "$DNSMASQ.noresolv" 2>/dev/null || true
	fi
	# The endpoint forwarders were only there to keep names resolvable while
	# lookups were tunnelled; with the resolver back on the WAN they are noise.
	for s in $(uci -q get awgsplit.dns.epserver 2>/dev/null || true); do
		uci -q del_list "$DNSMASQ.server=$s" 2>/dev/null || true
	done
	uci commit dhcp

	drop_route_sections
	uci commit network
	uci -q delete awgsplit.dns 2>/dev/null || true
	uci commit awgsplit

	ubus call network reload >/dev/null 2>&1 || /etc/init.d/network reload >/dev/null 2>&1 || true
	# Nothing to undo if this fails: the configuration is back where it started,
	# so the message from restart_dnsmasq is the whole answer.
	restart_dnsmasq || true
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
	# Replace, never append: the servers move with the connection. Removing the
	# value first also repairs a duplicate left by a hand edit.
	for s in $(uci -q get awgsplit.dns.server 2>/dev/null || true); do
		uci -q del_list "$DNSMASQ.server=$s" 2>/dev/null || true
	done
	uci -q delete awgsplit.dns.server 2>/dev/null || true
	for s in $servers; do
		uci -q del_list "$DNSMASQ.server=$s" 2>/dev/null || true
		uci add_list "$DNSMASQ.server=$s"
		uci add_list "awgsplit.dns.server=$s"
	done
	uci set "$DNSMASQ.noresolv=1"
	uci set "awgsplit.dns.iface=$iface"
	# Endpoint names must keep reaching the WAN resolver while everything else
	# is asked inside the tunnel.
	sync_endpoint_rules
	uci -q delete awgsplit.dns.blocked 2>/dev/null || true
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
	# The tunnel resolver is only useful if dnsmasq can still start with it. A
	# daemon that did not come back would leave the router's clients without
	# any name resolution, so the change is undone rather than kept.
	if ! restart_dnsmasq; then
		restore
		return 1
	fi
	log "name lookups go through $iface ($servers)"
}

# No tunnel can answer and no fallback was asked for: the router answers the one
# question it has to - where the endpoint of a configured connection is - and
# nothing else. That is dnsmasq with no default server at all: queries that do
# not match a domain forwarder come back REFUSED, so a program on the LAN cannot
# resolve anything over the WAN. The option is kept in awgsplit.dns, so the state
# is as explicit as the installed one and restore() still knows what to undo.
block() {
	local s prev
	if [ -z "$(uci -q get awgsplit.dns 2>/dev/null || true)" ]; then
		prev=$(uci -q get "$DNSMASQ.noresolv" 2>/dev/null || true)
		uci set awgsplit.dns=dns
		uci set "awgsplit.dns.prev_noresolv=$prev"
	fi
	for s in $(uci -q get awgsplit.dns.server 2>/dev/null || true); do
		uci -q del_list "$DNSMASQ.server=$s" 2>/dev/null || true
	done
	uci -q delete awgsplit.dns.server 2>/dev/null || true
	uci -q delete awgsplit.dns.iface 2>/dev/null || true
	uci set "$DNSMASQ.noresolv=1"
	uci set awgsplit.dns.blocked=1
	# The connection names are still resolved, by the WAN, on purpose.
	sync_endpoint_rules
	uci commit dhcp
	uci commit awgsplit

	# No host route is needed while nothing is asked inside a tunnel.
	drop_route_sections
	uci commit network
	ubus call network reload >/dev/null 2>&1 || /etc/init.d/network reload >/dev/null 2>&1 || true
	if ! restart_dnsmasq; then
		restore
		return 1
	fi
	log 'no tunnel can answer, and no fallback is set: name lookups are refused'
}

apply() {
	local want iface servers via
	want=$(uci -q get awgsplit.main.dns_tunnel 2>/dev/null || true)
	[ -n "$want" ] || want=1

	# The switch off is an explicit request: lookups belong to the normal
	# resolver, whatever anything else says.
	if [ "$want" != '1' ]; then
		restore
		return 0
	fi

	iface=$(pick_egress || true)
	if [ -n "$iface" ]; then
		servers=$(servers_of "$iface")
		# A healthy connection whose file carried no DNS = line cannot carry
		# lookups; fall through to the no-tunnel decision below.
		if [ -n "$servers" ]; then
			if ! same "$iface" "$servers"; then
				install "$iface" "$servers" || return 1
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
	if [ "$(fallback)" = '1' ]; then
		# The user asked for lookups to follow the traffic when no tunnel can
		# answer them.
		restore
		return 0
	fi

	# No tunnel can answer and no fallback was asked for. If some connection
	# does declare a DNS server, keep the resolver pointed at it: it is only
	# reachable through its own tunnel, so lookups fail while that tunnel is
	# down instead of leaking, and they come back the moment it does - without
	# another dnsmasq restart.
	iface=$(dns_capable_egress || true)
	if [ -n "$iface" ]; then
		if ! same "$iface" "$(servers_of "$iface")"; then
			install "$iface" "$(servers_of "$iface")" || return 1
		fi
		log 'no tunnel; name lookups stay inside the tunnel (no fallback)'
		return 0
	fi

	# No connection declares a DNS server at all: answer nothing but the
	# endpoint names the tunnels need, rather than quietly use the WAN.
	if same_blocked; then
		return 0
	fi
	block
	return $?
}

# Refresh only the endpoint forwarders. add.sh calls this before the new
# interface's first ifup: while lookups are tunnelled, that first attempt cannot
# succeed until the connection's own name reaches the WAN resolver. A no-op
# when no tunnel resolver is installed, because then the name already resolves.
sync_endpoints_only() {
	local before after
	[ -n "$(uci -q get awgsplit.dns 2>/dev/null || true)" ] || return 0
	[ "$(uci -q get awgsplit.main.dns_tunnel 2>/dev/null || true)" != '0' ] || return 0
	before=$(uci -q get awgsplit.dns.epserver 2>/dev/null || true)
	after=$(endpoint_rules)
	[ "$before" = "$after" ] && return 0
	write_endpoint_rules "$after"
	uci commit dhcp
	if ! restart_dnsmasq; then
		# A forwarder rule dnsmasq cannot parse is the likely cause, and it came
		# from this run. Put the set that worked back before returning.
		log "dnsmasq refused the endpoint forwarder ($after); keeping: $before"
		write_endpoint_rules "$before"
		uci commit dhcp
		restart_dnsmasq || true
		return 1
	fi
	log "endpoint forwarders updated: $after"
}

# Set one of the two switches and converge the resolver. When the change could
# not take - dnsmasq did not come back and apply() rolled the resolver back - the
# option is put back too, so the switch on the page shows what the router is
# really doing instead of a value nothing implements.
set_option() {   # $1 = option, $2 = value
	local prev
	prev=$(uci -q get "awgsplit.main.$1" 2>/dev/null || true)
	uci set "awgsplit.main.$1=$2"
	uci commit awgsplit
	apply && return 0
	if [ -n "$prev" ]; then
		uci set "awgsplit.main.$1=$prev"
	else
		uci -q delete "awgsplit.main.$1" 2>/dev/null || true
	fi
	uci commit awgsplit
	return 1
}

case "${1:-}" in
	--apply)
		apply
		;;
	--sync-endpoints)
		sync_endpoints_only
		;;
	--set)
		value=${2:-}
		case "$value" in
			0|1) : ;;
			*) echo 'usage: dns.sh --set 0|1' >&2; exit 2 ;;
		esac
		[ -f /etc/config/awgsplit ] || touch /etc/config/awgsplit 2>/dev/null || true
		uci -q get awgsplit.main >/dev/null 2>&1 || uci set awgsplit.main=global
		# A resolver change that killed dnsmasq was reverted above; the page
		# shows this message instead of a "Saved." that is not true.
		set_option dns_tunnel "$value" || {
			echo 'dnsmasq did not come back; the resolver setting was rolled back' >&2
			exit 1
		}
		echo "ok dns_tunnel=$value"
		;;
	--set-fallback)
		value=${2:-}
		case "$value" in
			0|1) : ;;
			*) echo 'usage: dns.sh --set-fallback 0|1' >&2; exit 2 ;;
		esac
		[ -f /etc/config/awgsplit ] || touch /etc/config/awgsplit 2>/dev/null || true
		uci -q get awgsplit.main >/dev/null 2>&1 || uci set awgsplit.main=global
		set_option dns_fallback "$value" || {
			echo 'dnsmasq did not come back; the resolver setting was rolled back' >&2
			exit 1
		}
		echo "ok dns_fallback=$value"
		;;
	*)
		echo 'usage: dns.sh --apply | --sync-endpoints | --set 0|1 | --set-fallback 0|1' >&2
		exit 2
		;;
esac

