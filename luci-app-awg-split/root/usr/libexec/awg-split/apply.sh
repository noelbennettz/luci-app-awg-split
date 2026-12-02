#!/bin/sh
# Turn the pasted list into a pbr policy.
#
# Addresses only, on purpose: this firmware routes by destination address, so a
# rule is a pure nft match and never depends on what some client resolved a name
# to. That also means no dnsmasq nftset, no resolver_set and no DNS hijacking.
#
# Everything the user typed arrives as separate arguments; this script never
# evaluates it.
#
# Usage: apply.sh --iface awg0 --mode split|global [--v4 LIST] [--v6 LIST]
set -e

IFACE=''
MODE='split'
V4=''
V6=''
VIA=''
FAILOPEN=''

while [ $# -gt 0 ]; do
	case "$1" in
		--iface) IFACE=$2; shift 2 ;;
		--mode)  MODE=$2; shift 2 ;;
		--v4)    V4=$2; shift 2 ;;
		--v6)    V6=$2; shift 2 ;;
		--via)   VIA=$2; shift 2 ;;
		--fail-open) FAILOPEN=$2; shift 2 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

[ -n "$IFACE" ] || { echo "missing --iface" >&2; exit 2; }

# uci refuses to create a section in a config file that does not exist yet, and
# an upgraded or hand-cleaned system may have lost the default one.
[ -f /etc/config/awgsplit ] || touch /etc/config/awgsplit

POLICY=awgsplit_main
has_v6=0
if [ -n "$V6" ]; then
	has_v6=1
fi
if [ "$MODE" = 'global' ]; then
	has_v6=1
fi

# ---- persist what the user chose -----------------------------------------
# The delete has to be committed before the section is created again: uci keeps
# the pending delete and the pending create under the same name, and list
# options from the old section survive (or the new ones get lost). This was
# visible as a stale dest_addr on the pbr policy and as an empty rule list.
OLD_FAILOPEN=$(uci -q get awgsplit.main.fail_open || true)
OLD_VIA=$(uci -q get awgsplit.rules.via || true)
# Advanced knobs are not part of the page's Apply; they have to survive it.
OLD_INTERVAL=$(uci -q get awgsplit.main.probe_interval || true)
OLD_STALE=$(uci -q get awgsplit.main.probe_stale || true)
OLD_RECOVER=$(uci -q get awgsplit.main.recover_after || true)
uci -q delete awgsplit.main 2>/dev/null || true
uci -q delete awgsplit.rules 2>/dev/null || true
uci commit awgsplit

uci set awgsplit.main=global
uci set awgsplit.main.enabled=1
uci set awgsplit.main.mode="$MODE"
uci set awgsplit.main.iface="$IFACE"
uci set awgsplit.main.fail_open="${FAILOPEN:-${OLD_FAILOPEN:-0}}"
if [ -n "$OLD_INTERVAL" ]; then
	uci set awgsplit.main.probe_interval="$OLD_INTERVAL"
fi
if [ -n "$OLD_STALE" ]; then
	uci set awgsplit.main.probe_stale="$OLD_STALE"
fi
if [ -n "$OLD_RECOVER" ]; then
	uci set awgsplit.main.recover_after="$OLD_RECOVER"
fi

uci set awgsplit.rules=rule
uci set awgsplit.rules.enabled=1

# Egress order: the list the watchdog walks, first healthy one wins. Defaults to
# the previous order, then to the interface that carries the policy.
if [ -z "$VIA" ]; then
	VIA="$OLD_VIA"
fi
if [ -z "$VIA" ]; then
	VIA="$IFACE"
fi
for i in $VIA; do
	uci add_list "awgsplit.rules.via=$i"
done
printf '%s\n' "$V4" | while IFS= read -r d; do
	[ -n "$d" ] || continue
	uci add_list "awgsplit.rules.dest=$d"
done
printf '%s\n' "$V6" | while IFS= read -r d; do
	[ -n "$d" ] || continue
	uci add_list "awgsplit.rules.dest6=$d"
done
uci commit awgsplit

# ---- the pbr policy -------------------------------------------------------
# pbr sorts dest_addr by family on its own, so IPv4 and IPv6 go into the same
# list and end up as inline nft rules instead of set elements.
uci -q delete "pbr.$POLICY" 2>/dev/null || true
uci commit pbr
uci set "pbr.$POLICY=policy"
uci set "pbr.$POLICY.enabled=1"
uci set "pbr.$POLICY.name=$POLICY"
uci add_list "pbr.$POLICY.interface=$IFACE"

if [ "$MODE" = 'global' ]; then
	uci add_list "pbr.$POLICY.dest_addr=0.0.0.0/0"
	uci add_list "pbr.$POLICY.dest_addr=::/0"
else
	printf '%s\n' "$V4" | while IFS= read -r d; do
		[ -n "$d" ] || continue
		uci add_list "pbr.$POLICY.dest_addr=$d"
	done
	printf '%s\n' "$V6" | while IFS= read -r d; do
		[ -n "$d" ] || continue
		uci add_list "pbr.$POLICY.dest_addr=$d"
	done
fi

uci set pbr.config.enabled=1
uci set pbr.config.strict_enforcement=1
# pbr 1.2.2 decides "is this a tunnel?" with is_wg(), which only accepts a
# protocol whose name starts with "wireguard". An amneziawg interface is
# therefore "unknown" and the policy is rejected, so every awg interface is
# added to the supported_interface whitelist. Rebuilt from scratch each time so
# removed interfaces do not linger.
uci -q delete pbr.config.supported_interface 2>/dev/null || true
for i in $(uci show network | sed -n "s/^network\.\([^.=]*\)\.proto='amneziawg'$/\1/p"); do
	uci add_list "pbr.config.supported_interface=$i"
done
if [ "$has_v6" = 1 ]; then
	uci set pbr.config.ipv6_enabled=1
fi
uci commit pbr

# An earlier build of this app hijacked DNS (53 redirect, 853 reject) to make
# domain rules work. Address-only routing does not need it, so leftover rules are
# removed instead of quietly breaking a client's own resolver.
changed_fw=0
if uci -q delete firewall.awgsplit_dns 2>/dev/null; then
	changed_fw=1
fi
if uci -q delete firewall.awgsplit_dot 2>/dev/null; then
	changed_fw=1
fi
if [ "$changed_fw" = 1 ]; then
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1 || true
fi

/etc/init.d/pbr reload >/dev/null 2>&1 || /etc/init.d/pbr restart >/dev/null 2>&1 || true
echo "ok $MODE via $IFACE"
