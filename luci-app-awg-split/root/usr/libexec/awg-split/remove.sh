#!/bin/sh
# Remove an interface and everything that belongs to it: the peer sections that
# reference it, the interface itself, and the split-routing policy if that
# interface was the one carrying it. Nothing is left behind for the next scan to
# trip over.
#
# Usage: remove.sh awg0
set -e

NAME=$1
[ -n "$NAME" ] || { echo "usage: remove.sh <interface>" >&2; exit 2; }

ifdown "$NAME" >/dev/null 2>&1 || true

for s in $(uci -q show network | sed -n "s/^network\.\([^.=]*\)=amneziawg_${NAME}\$/\1/p"); do
	uci -q delete "network.$s"
done
uci -q delete "network.$NAME" || true
uci commit network

# A policy that names a removed interface makes pbr log "unknown interface" on
# every start and route nothing, so it goes with the interface.
if [ "$(uci -q get awgsplit.main.iface)" = "$NAME" ]; then
	uci -q delete pbr.awgsplit_main 2>/dev/null || true
	uci commit pbr
	uci -q delete awgsplit.main 2>/dev/null || true
	uci -q delete awgsplit.rules 2>/dev/null || true
	uci commit awgsplit
	/etc/init.d/pbr reload >/dev/null 2>&1 || true
fi

ubus call network reload >/dev/null 2>&1 || /etc/init.d/network reload >/dev/null 2>&1 || true
echo "ok $NAME removed"
