#!/bin/sh
# shellcheck disable=SC3043  # 'local' is part of busybox ash, which is what OpenWrt runs
# The leak guard for the split list.
#
# A pbr policy only exists while pbr itself is running and has applied it. At
# boot there is a gap: fw4 loads pbr's saved nft file at START=19, but pbr only
# installs the ip rule and route table at START=20. For that moment - and for
# any later moment when pbr is stopped, crashed or rejected the policy - the
# marked packets fall through to the main table and leave by the WAN.
#
# This helper writes a chain into fw4's own table. It drops the listed
# destinations (and devices) when the packet would leave through a WAN device;
# traffic that leaves through a tunnel, or stays on the LAN, is untouched. fw4
# loads it at START=19, before the LAN can send a packet, and again on every
# firewall reload; there is exactly one copy because it lives in the table fw4
# rebuilds.
#
# The rule is deliberately independent of pbr's marks and tables: it enforces
# the promise "listed traffic does not leave by the WAN" even when the routing
# engine is not there to enforce it. The WAN devices are taken from the wan/wan6
# configuration and the default route, and the LAN device is never included, so
# a VLAN or bridge on the LAN cannot be mistaken for a WAN. With fail_open=1
# the user asked for the WAN instead, so the file is removed rather than kept.
#
# Only forwarded LAN traffic is covered. The router's own path has to stay
# open: the endpoint name and the WAN resolver must be reachable before any
# tunnel can come up, so filtering router output would lock the tunnel out of
# its own bootstrap.
#
# Usage: guard.sh --write | --arm | --drop
set -u

LIB=${AWGSPLIT_DIR:-/usr/libexec/awg-split}
# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. "$LIB/common.sh"

POLICY=awgsplit_main
NFT=${AWGSPLIT_NFT:-nft}
FILE=${AWGSPLIT_GUARD_FILE:-/usr/share/nftables.d/ruleset-post/40-awgsplit-guard.nft}

log() { logger -t awgsplit "$*"; }

# "1.2.3.0/24 4.5.6.0/24" -> "1.2.3.0/24,4.5.6.0/24". busybox tr does not
# understand [:space:], so the rewrite is sed's.
csv() {
	printf '%s\n' "$1" | sed 's/[[:space:]][[:space:]]*/,/g; s/^,//; s/,$//'
}

# UCI is root-only, but a hand edit is still one typo away from breaking the
# nft load; keeping only address-shaped tokens makes the guard fail open
# instead of writing a rule with a different meaning.
clean() {
	local out=''
	for t in $1; do
		case "$t" in
			''|*[!0-9A-Fa-f:./]*) continue ;;
		esac
		out="$out $t"
	done
	echo "${out# }"
}

# Interface names go into an nft string; only names the kernel accepts.
iface_ok() {
	case "$1" in
		''|*[!A-Za-z0-9_.-]*) return 1 ;;
	esac
	return 0
}

fail_open_on() {
	[ "$(uci -q get awgsplit.main.fail_open 2>/dev/null || true)" = '1' ]
}

policy_present() {
	uci -q get "pbr.$POLICY" >/dev/null 2>&1
}

# Every amneziawg interface may carry the policy after a failover; the guard
# does not need that list any more. The LAN side is left alone by matching only
# the WAN devices, so a VLAN or a bridge on the LAN is never guessed at.
lan_dev() {
	local d
	d=$(uci -q get network.lan.device 2>/dev/null || true)
	[ -n "$d" ] || d=$(uci -q get network.lan.ifname 2>/dev/null | awk '{print $1}')
	[ -n "$d" ] || d=br-lan
	echo "$d"
}

default_devs() {
	{ ip route show default 2>/dev/null; ip -6 route show default 2>/dev/null; } |
		sed -n 's/.* dev \([^ ]*\).*/\1/p'
}

# The devices through which a packet can leave for the internet. The explicit
# wan/wan6 configuration is used because it survives the WAN being down; the
# default route covers a WAN under a different name. The LAN device is removed
# from the default-route half: a router behind another router sees a default
# route on its LAN, and treating that as its WAN would drop LAN-to-LAN traffic.
wan_ifaces() {
	local n d lan
	lan=$(lan_dev)
	{
		for n in wan wan6; do
			uci -q get "network.$n.device" 2>/dev/null || true
			uci -q get "network.$n.ifname" 2>/dev/null || true
			# PPPoE renames the interface; the kernel name is predictable.
			if [ "$(uci -q get "network.$n.proto" 2>/dev/null || true)" = 'pppoe' ]; then
				echo "pppoe-$n"
			fi
			d=$(ubus call "network.interface.$n" status 2>/dev/null |
				jsonfilter -e '@.l3_device' 2>/dev/null || true)
			[ -n "$d" ] && echo "$d"
		done
		for d in $(default_devs); do
			[ "$d" = "$lan" ] || echo "$d"
		done
	} | tr ' ' '\n' | while read -r d; do
		iface_ok "$d" || continue
		case "$d" in awg*) continue ;; esac
		echo "$d"
	done | awk '!seen[$0]++'
}

drop() {
	# The chain lives in fw4's table, which fw4 rebuilds on every reload; no
	# second copy can survive there.
	"$NFT" flush chain inet fw4 awgsplit_guard >/dev/null 2>&1 || true
	"$NFT" delete chain inet fw4 awgsplit_guard >/dev/null 2>&1 || true
}

# Build the persisted chain. The parsed lists are left in V4C/V6C/S4C/S6C for
# the caller. Returns 1 when there is nothing to guard.
build_file() {
	local mode v4 v6 s4 s6 wans oifs t

	fail_open_on && return 1
	policy_present || return 1

	wans=$(wan_ifaces)
	[ -n "$wans" ] || return 1
	oifs=''
	for t in $wans; do
		[ -n "$oifs" ] && oifs="$oifs, "
		oifs="$oifs\"$t\""
	done

	mode=$(uci -q get awgsplit.main.mode 2>/dev/null || true)
	[ -n "$mode" ] || mode='split'
	if [ "$mode" = 'global' ]; then
		v4=0.0.0.0/0
		v6=::/0
	else
		v4=$(uci -q get awgsplit.rules.dest 2>/dev/null || true)
		v6=$(uci -q get awgsplit.rules.dest6 2>/dev/null || true)
	fi
	s4=$(uci -q get awgsplit.rules.src 2>/dev/null || true)
	s6=$(uci -q get awgsplit.rules.src6 2>/dev/null || true)

	v4=$(clean "$v4")
	v6=$(clean "$v6")
	s4=$(clean "$s4")
	s6=$(clean "$s6")
	[ -n "$v4$v6" ] || return 1

	V4C=$(csv "$v4")
	V6C=$(csv "$v6")
	S4C=$(csv "$s4")
	S6C=$(csv "$s6")
	OIFS=" oifname { $oifs }"

	mkdir -p "$(dirname "$FILE")" 2>/dev/null || return 1
	umask 022
	{
		printf 'add chain inet fw4 awgsplit_guard {\n'
		printf '\ttype filter hook forward priority -5; policy accept;\n'
		if [ -n "$V4C" ]; then
			printf '\tip'
			[ -n "$S4C" ] && printf ' saddr { %s } ip' "$S4C"
			printf ' daddr { %s }%s counter drop\n' "$V4C" "$OIFS"
		fi
		if [ -n "$V6C" ]; then
			printf '\tip6'
			[ -n "$S6C" ] && printf ' saddr { %s } ip6' "$S6C"
			printf ' daddr { %s }%s counter drop\n' "$V6C" "$OIFS"
		fi
		printf '}\n'
	} > "$FILE" || return 1
	return 0
}

# Write the file fw4 reads and put the same chain in place now, so an Apply
# takes effect without waiting for a reload. With nothing to guard the file is
# removed, so the next boot/firewall reload has no chain either.
write_guard() {
	if ! build_file; then
		rm -f "$FILE" 2>/dev/null || true
		drop
		return 0
	fi
	drop
	"$NFT" -f "$FILE" >/dev/null 2>&1 || log 'nft refused the leak guard'
	return 0
}

case "${1:-}" in
	--write)
		write_guard
		;;
	--drop)
		drop
		;;
	*)
		echo 'usage: guard.sh --write | --drop' >&2
		exit 2
		;;
esac
