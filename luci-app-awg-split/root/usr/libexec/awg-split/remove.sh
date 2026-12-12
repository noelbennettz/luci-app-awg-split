#!/bin/sh
# Remove an interface and everything that belongs to it: the peer sections that
# reference it, the interface itself, its DNS line, and the split-routing policy
# if that interface was the one carrying it. The split list itself is kept: it is
# the user's work, and a new tunnel can be pointed at it again in one Apply.
#
# Usage: remove.sh awg0
set -e

# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. /usr/libexec/awg-split/common.sh

NAME=$1
[ -n "$NAME" ] || { echo "usage: remove.sh <interface>" >&2; exit 2; }

ifdown "$NAME" >/dev/null 2>&1 || true

for s in $(uci -q show network | sed -n "s/^network\.\([^.=]*\)=amneziawg_${NAME}\$/\1/p"); do
	uci -q delete "network.$s"
done
uci -q delete "network.$NAME" || true
uci commit network
# The interface is gone from network, so pbr's whitelist must not keep naming it.
sync_supported_ifaces

# The DNS line belongs to the connection that carried it.
uci -q delete "awgsplit.dns_$NAME" 2>/dev/null || true
uci commit awgsplit

# A policy that names a removed interface makes pbr log "unknown interface" on
# every start and route nothing, so it goes with the interface. The destination
# list and the failover settings are the user's own work: they stay, so a new
# connection can be pointed at the same list without retyping it. Only the dead
# name is dropped from the egress order.
VIA=$(uci -q get awgsplit.rules.via || true)
if [ -n "$VIA" ]; then
	uci -q delete awgsplit.rules.via 2>/dev/null || true
	for i in $VIA; do
		[ "$i" = "$NAME" ] || uci add_list "awgsplit.rules.via=$i"
	done
	uci commit awgsplit
fi

if [ "$(uci -q get awgsplit.main.iface)" = "$NAME" ]; then
	uci -q delete pbr.awgsplit_main 2>/dev/null || true
	uci commit pbr
	uci -q delete awgsplit.main.iface 2>/dev/null || true
	uci commit awgsplit
	/etc/init.d/pbr reload >/dev/null 2>&1 || true
fi

ubus call network reload >/dev/null 2>&1 || /etc/init.d/network reload >/dev/null 2>&1 || true
# The policy may have gone with the interface; the next boot's guard must not
# keep blocking a list that nothing routes any more.
/usr/libexec/awg-split/guard.sh --write >/dev/null 2>&1 || true
# The connection that was carrying the lookups is gone; converge the resolver
# now instead of waiting for the next watchdog round.
/usr/libexec/awg-split/dns.sh --apply >/dev/null 2>&1 || true
# Drop the watchdog state for this interface as well: a new connection may take
# the same name, and it must not inherit a manual-disconnect marker or backoff.
state_forget "$NAME"
echo "ok $NAME removed"
