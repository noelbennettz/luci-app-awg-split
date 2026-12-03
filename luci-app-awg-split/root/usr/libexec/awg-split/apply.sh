#!/bin/sh
# Turn the pasted list into a pbr policy.
#
# Addresses only, on purpose: this firmware routes by destination address, so a
# rule is a pure nft match and never depends on what some client resolved a name
# to. That also means no dnsmasq nftset, no resolver_set and no DNS hijacking.
# Sending the router's own lookups through the tunnel is a separate, global
# switch and lives in dns.sh; this script only leaves the resolver alone.
#
# Everything the user typed arrives as separate arguments; this script never
# evaluates it.
#
# Usage: apply.sh --iface awg0 --mode split|global [--v4 LIST] [--v6 LIST]
# The egress order and fail-open have their own helper (set-egress.sh); this
# one keeps whatever they last wrote.
set -e

# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. /usr/libexec/awg-split/common.sh

IFACE=''
MODE='split'
V4=''
V6=''

while [ $# -gt 0 ]; do
	case "$1" in
		--iface) IFACE=$2; shift 2 ;;
		--mode)  MODE=$2; shift 2 ;;
		--v4)    V4=$2; shift 2 ;;
		--v6)    V6=$2; shift 2 ;;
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
OLD_PROBE_FAIL=$(uci -q get awgsplit.main.probe_fail || true)
OLD_PROBE_TIMEOUT=$(uci -q get awgsplit.main.probe_timeout || true)
OLD_RECOVER_FAIL=$(uci -q get awgsplit.main.recover_fail || true)
OLD_RECOVER_FIRST=$(uci -q get awgsplit.main.recover_first || true)
OLD_RECOVER_MAX=$(uci -q get awgsplit.main.recover_max || true)
OLD_DNS_FALLBACK=$(uci -q get awgsplit.main.dns_fallback || true)
# The DNS switch is global and applied on its own; applying the split list must
# not reset it to the default.
OLD_DNS=$(uci -q get awgsplit.main.dns_tunnel || true)
uci -q delete awgsplit.main 2>/dev/null || true
uci -q delete awgsplit.rules 2>/dev/null || true
uci commit awgsplit

uci set awgsplit.main=global
uci set awgsplit.main.mode="$MODE"
uci set awgsplit.main.iface="$IFACE"
uci set awgsplit.main.fail_open="${OLD_FAILOPEN:-0}"
if [ -n "$OLD_INTERVAL" ]; then
	uci set awgsplit.main.probe_interval="$OLD_INTERVAL"
fi
if [ -n "$OLD_STALE" ]; then
	uci set awgsplit.main.probe_stale="$OLD_STALE"
fi
if [ -n "$OLD_RECOVER" ]; then
	uci set awgsplit.main.recover_after="$OLD_RECOVER"
fi
if [ -n "$OLD_PROBE_FAIL" ]; then
	uci set awgsplit.main.probe_fail="$OLD_PROBE_FAIL"
fi
if [ -n "$OLD_PROBE_TIMEOUT" ]; then
	uci set awgsplit.main.probe_timeout="$OLD_PROBE_TIMEOUT"
fi
if [ -n "$OLD_RECOVER_FAIL" ]; then
	uci set awgsplit.main.recover_fail="$OLD_RECOVER_FAIL"
fi
if [ -n "$OLD_RECOVER_FIRST" ]; then
	uci set awgsplit.main.recover_first="$OLD_RECOVER_FIRST"
fi
if [ -n "$OLD_RECOVER_MAX" ]; then
	uci set awgsplit.main.recover_max="$OLD_RECOVER_MAX"
fi
if [ -n "$OLD_DNS_FALLBACK" ]; then
	uci set awgsplit.main.dns_fallback="$OLD_DNS_FALLBACK"
fi
if [ -n "$OLD_DNS" ]; then
	uci set awgsplit.main.dns_tunnel="$OLD_DNS"
fi

uci set awgsplit.rules=rule

# Egress order: the list the watchdog walks, first healthy one wins. Apply does
# not change it; a new policy just has to name something, so the previous order
# (or the interface carrying the policy) is used when there is none yet.
VIA="$OLD_VIA"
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
if [ "$has_v6" = 1 ]; then
	uci set pbr.config.ipv6_enabled=1
fi
# The whitelist pbr needs for a protocol it does not recognise lives in
# common.sh, because the watchdog and the add/remove helpers need it too.
sync_supported_ifaces

# An earlier build of this app hijacked DNS (53 redirect, 853 reject) to make
# domain rules work. Address-only routing does not need it, so leftover firewall
# sections are removed instead of quietly breaking a client's own resolver.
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
# The resolver follows the tunnel that now carries traffic. dns.sh decides
# whether it can (the option is on, the tunnel is healthy, its file carried a
# DNS line) and is a no-op otherwise.
/usr/libexec/awg-split/dns.sh --apply >/dev/null 2>&1 || true
echo "ok $MODE via $IFACE"
