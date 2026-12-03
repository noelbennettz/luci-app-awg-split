#!/bin/sh
# Create an AmneziaWG interface and its peer.
#
# Every value arrives as its own argv element, so nothing a user pastes is ever
# evaluated by a shell. The interface name is chosen by the UI (awg0, awg1, ...).
#
# Usage: add.sh --name awg0 --private-key K [--address A]... [--mtu N]
#               --peer-key K [--psk K] --endpoint-host H --endpoint-port P
#               [--allowed-ip A]... [--dns IP]... [--keepalive N]
#               [--awg option=value]...
set -e

# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. /usr/libexec/awg-split/common.sh

NAME=; KEY=; MTU=; PEER=; PSK=; EHOST=; EPORT=; KEEP=
ADDRS=""; AIPS=""; AWGS=""; DNSS=""

while [ $# -gt 0 ]; do
	case "$1" in
		--name)          NAME=$2; shift 2 ;;
		--private-key)   KEY=$2; shift 2 ;;
		--mtu)           MTU=$2; shift 2 ;;
		--address)       ADDRS="$ADDRS$2
"; shift 2 ;;
		--peer-key)      PEER=$2; shift 2 ;;
		--psk)           PSK=$2; shift 2 ;;
		--endpoint-host) EHOST=$2; shift 2 ;;
		--endpoint-port) EPORT=$2; shift 2 ;;
		--allowed-ip)    AIPS="$AIPS$2
"; shift 2 ;;
		--dns)           DNSS="$DNSS$2
"; shift 2 ;;
		--keepalive)     KEEP=$2; shift 2 ;;
		--awg)           AWGS="$AWGS$2
"; shift 2 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

[ -n "$NAME" ] || { echo "missing --name" >&2; exit 2; }
[ -n "$KEY" ]  || { echo "missing --private-key" >&2; exit 2; }
[ -n "$PEER" ] || { echo "missing --peer-key" >&2; exit 2; }
[ -n "$EHOST" ] || { echo "missing --endpoint-host" >&2; exit 2; }

PEERSEC="${NAME}peer"

# Replace, never merge: the UI only calls this for a name it just picked, but a
# leftover section with the same name must not keep an old key around.
uci -q delete "network.$NAME" || true
for s in $(uci -q show network | sed -n "s/^network\.\([^.=]*\)=amneziawg_${NAME}\$/\1/p"); do
	uci -q delete "network.$s"
done

uci set "network.$NAME=interface"
uci set "network.$NAME.proto=amneziawg"
uci set "network.$NAME.private_key=$KEY"
# Written out because netifd's default for 'auto' is yes: a tunnel that should
# survive a reboot says so, and the page's switch has a value to flip.
uci set "network.$NAME.auto=1"
if [ -n "$MTU" ]; then
	uci set "network.$NAME.mtu=$MTU"
fi

printf '%s' "$ADDRS" | while IFS= read -r a; do
	[ -n "$a" ] || continue
	uci add_list "network.$NAME.addresses=$a"
done

# Obfuscation parameters: option=value pairs already in UCI spelling (awg_jc=4).
printf '%s' "$AWGS" | while IFS= read -r kv; do
	[ -n "$kv" ] || continue
	uci set "network.$NAME.${kv%%=*}=${kv#*=}"
done

uci set "network.$PEERSEC=amneziawg_$NAME"
uci set "network.$PEERSEC.public_key=$PEER"
if [ -n "$PSK" ]; then
	uci set "network.$PEERSEC.preshared_key=$PSK"
fi
printf '%s' "$AIPS" | while IFS= read -r a; do
	[ -n "$a" ] || continue
	uci add_list "network.$PEERSEC.allowed_ips=$a"
done
[ -n "$(uci -q get "network.$PEERSEC.allowed_ips")" ] || \
	uci add_list "network.$PEERSEC.allowed_ips=0.0.0.0/0"
uci set "network.$PEERSEC.endpoint_host=$EHOST"
uci set "network.$PEERSEC.endpoint_port=${EPORT:-51820}"
if [ -n "$KEEP" ]; then
	uci set "network.$PEERSEC.persistent_keepalive=$KEEP"
fi
# Split routing and failover are decided in one place; the tunnel must not take
# the default route on its own.
uci set "network.$PEERSEC.route_allowed_ips=0"

uci commit network

# pbr only routes through a protocol it recognises as a tunnel, and an
# amneziawg interface is not one. Rebuilding the whitelist here is what makes a
# second connection usable before the next Apply.
sync_supported_ifaces

# The DNS = line is kept with the connection it came from: it is only used while
# this connection is the one carrying traffic, and a second paste must not
# overwrite the first one's resolver.
uci -q delete "awgsplit.dns_$NAME" 2>/dev/null || true
if [ -n "$DNSS" ]; then
	[ -f /etc/config/awgsplit ] || touch /etc/config/awgsplit
	uci set "awgsplit.dns_$NAME=dns"
	printf '%s' "$DNSS" | while IFS= read -r d; do
		[ -n "$d" ] || continue
		uci add_list "awgsplit.dns_$NAME.server=$d"
	done
fi
uci commit awgsplit

# A new (or re-added) interface starts with a clean slate: no manual-disconnect
# marker from an older tunnel of the same name, no backoff, no stale probe
# verdict.
state_forget "$NAME"

# netifd only reads the new sections on reload; without this the interface exists
# in UCI but not in the network layer, and $NAME has no device yet.
ubus call network reload >/dev/null 2>&1 || /etc/init.d/network reload >/dev/null 2>&1 || true
sleep 1
# While lookups are tunnelled, dnsmasq cannot resolve this connection's endpoint
# name until it has a forwarder to the WAN, and the ifup below would fail. Add it
# first; dns.sh does nothing when no tunnel resolver is installed.
/usr/libexec/awg-split/dns.sh --sync-endpoints >/dev/null 2>&1 || true
ifup "$NAME" >/dev/null 2>&1 || true
echo "ok $NAME"
