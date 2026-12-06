#!/bin/sh
# shellcheck disable=SC3043  # 'local' is part of busybox ash, which is what OpenWrt runs
# Create an AmneziaWG interface and its peer.
#
# Every value arrives as its own argv element, so nothing a user pastes is ever
# evaluated by a shell. The interface name is chosen by the UI (awg0, awg1, ...).
#
# Usage: add.sh --name awg0 --private-key K [--address A]... [--mtu N]
#               --peer-key K [--psk K] --endpoint-host H --endpoint-port P
#               [--allowed-ip A]... [--dns IP]... [--keepalive N]
#               [--label NAME] [--awg option=value]...
set -e

LIB=${AWGSPLIT_DIR:-/usr/libexec/awg-split}
# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. "$LIB/common.sh"

die() { echo "$*" >&2; exit 2; }

NAME=; KEY=; MTU=; PEER=; PSK=; EHOST=; EPORT=; KEEP=; LABEL=
ADDRS=""; AIPS=""; AWGS=""; DNSS=""

while [ $# -gt 0 ]; do
	case "$1" in
		--name)          NAME=$2; shift 2 ;;
		--label)         LABEL=$2; shift 2 ;;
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

[ -n "$NAME" ] || die "missing --name"
[ -n "$KEY" ]  || die "missing --private-key"
[ -n "$PEER" ] || die "missing --peer-key"
[ -n "$EHOST" ] || die "missing --endpoint-host"

# ---------------------------------------------------------------------------
# What may reach UCI.
#
# The page calls this with values its own parsers produced, but the script is
# also the scripted way to create a connection, and every value below lands in
# /etc/config. A name that is not an interface name, a port outside 1-65535 or a
# key of the wrong length would not fail here - it would fail later, as a tunnel
# that never comes up, and the page would have said "added". A slash or a space
# in the endpoint host is worse: it becomes a dnsmasq forwarder, and a bad one
# keeps dnsmasq from starting at all.
#
# Everything is checked before the first write, so a rejected call leaves the
# configuration exactly as it was.
# ---------------------------------------------------------------------------
case "$NAME" in
	[a-z]*) : ;;
	*) die "invalid interface name: $NAME" ;;
esac
case "$NAME" in
	*[!a-z0-9_]*) die "invalid interface name: $NAME" ;;
esac

# 44 Base64 characters: what a WireGuard/AmneziaWG key encodes to.
check_key() {
	case "$1" in
		*[!A-Za-z0-9+/=]*) die "invalid $2: not Base64" ;;
	esac
	[ ${#1} -eq 44 ] || die "invalid $2: 44 Base64 characters expected, got ${#1}"
}
check_key "$KEY" private-key
check_key "$PEER" peer-key
if [ -n "$PSK" ]; then
	check_key "$PSK" psk
fi

case "$EPORT" in
	'') EPORT=51820 ;;
	*[!0-9]*) die "invalid endpoint port: $EPORT" ;;
esac
if [ "$EPORT" -lt 1 ] || [ "$EPORT" -gt 65535 ]; then
	die "invalid endpoint port: $EPORT"
fi

# A name, an IPv4 address or an IPv6 address; nothing that could be read as a
# dnsmasq rule or a UCI path.
case "$EHOST" in
	*[!A-Za-z0-9._:-]*) die "invalid endpoint host: $EHOST" ;;
esac

if [ -n "$MTU" ]; then
	case "$MTU" in
		*[!0-9]*) die "invalid mtu: $MTU" ;;
	esac
fi
if [ -n "$KEEP" ]; then
	case "$KEEP" in
		*[!0-9]*) die "invalid keepalive: $KEEP" ;;
	esac
fi

# The display name: shown on the page, stored as network.<name>.description.
# Spaces and non-ASCII are fine (server names are often neither English nor one
# word), but a control character would corrupt /etc/config/network, and the
# ceiling is the same 40 characters the page's rename field allows - counted in
# bytes, so a name in a multi-byte script is not cut short.
if [ -n "$LABEL" ]; then
	case "$LABEL" in
		*[[:cntrl:]]*) die "invalid label: control characters" ;;
	esac
	if [ ${#LABEL} -gt 160 ]; then
		die "invalid label: too long"
	fi
fi

# Addresses, allowed IPs and resolvers: digits, hex, dots, colons and a prefix
# length. The UI produces CIDR; anything else here is a caller that is not the
# UI. Globbing is off for the check, so a pasted "*" cannot turn into file names.
check_addr() {
	case "$1" in
		''|*[!0-9A-Fa-f:./]*) die "invalid address: $1" ;;
	esac
}
set -f
for a in $ADDRS $AIPS $DNSS; do
	check_addr "$a"
done
set +f
# Two addresses on one line would become one UCI list member with a space in it.
case "$ADDRS$AIPS$DNSS" in
	*' '*|*'	'*) die "invalid address: whitespace inside an address" ;;
esac

# Obfuscation options arrive as option=value lines; the key is part of a UCI
# path, so only the option names the protocol module has are accepted - anything
# with a dot in it would address a different section.
check_awg_opts() {
	local kv
	while IFS= read -r kv; do
		[ -n "$kv" ] || continue
		case "${kv%%=*}" in
			awg_[a-z][a-z0-9_]*) : ;;
			*) die "invalid obfuscation option: ${kv%%=*}" ;;
		esac
	done <<EOF
$AWGS
EOF
}
if [ -n "$AWGS" ]; then
	check_awg_opts
fi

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
# What the client called this server ("Amsterdam"). A description is display
# only - the interface name stays awg0, because pbr and the watchdog point at
# that - but it is the difference between a first paste that reads as a server
# and one that reads as a piece of plumbing.
if [ -n "$LABEL" ]; then
	uci set "network.$NAME.description=$LABEL"
fi
if [ -n "$MTU" ]; then
	uci set "network.$NAME.mtu=$MTU"
fi

printf '%s' "$ADDRS" | while IFS= read -r a; do
	[ -n "$a" ] || continue
	uci add_list "network.$NAME.addresses=$a"
done

# Obfuscation parameters: option=value pairs already in UCI spelling (awg_jc=4),
# checked before the first write above.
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
uci set "network.$PEERSEC.endpoint_port=$EPORT"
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
# overwrite the first one's resolver. A system whose /etc/config/awgsplit was
# removed by hand still gets its tunnel - the DNS line is an extra, and losing
# it must not turn a created connection into an error.
uci -q delete "awgsplit.dns_$NAME" 2>/dev/null || true
if [ -n "$DNSS" ]; then
	[ -f /etc/config/awgsplit ] || touch /etc/config/awgsplit 2>/dev/null || true
	if [ -f /etc/config/awgsplit ]; then
		uci set "awgsplit.dns_$NAME=dns"
		printf '%s' "$DNSS" | while IFS= read -r d; do
			[ -n "$d" ] || continue
			uci add_list "awgsplit.dns_$NAME.server=$d"
		done
	else
		echo "warning: /etc/config/awgsplit is missing; $NAME has no resolver of its own" >&2
	fi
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
"$LIB/dns.sh" --sync-endpoints >/dev/null 2>&1 || true
ifup "$NAME" >/dev/null 2>&1 || true
echo "ok $NAME"
