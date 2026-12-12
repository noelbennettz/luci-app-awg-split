#!/bin/sh
# shellcheck disable=SC3043  # 'local' is part of busybox ash, which is what OpenWrt runs
# Turn the pasted list into a pbr policy.
#
# Addresses only, on purpose: this firmware routes by destination address, so a
# rule is a pure nft match and never depends on what some client resolved a name
# to. That also means no dnsmasq nftset, no resolver_set and no DNS hijacking;
# the resolver has its own helper (dns.sh) and is only converged at the end.
#
# Everything the user typed arrives as separate arguments; this script never
# evaluates it.
#
# Usage: apply.sh --iface awg0 --mode split|global [--v4 LIST] [--v6 LIST]
#                 [--src LIST] [--src6 LIST] [--block-v6 0|1]
# The egress order and fail-open have their own helper (set-egress.sh); this
# one keeps whatever they last wrote.
set -e

LIB=${AWGSPLIT_DIR:-/usr/libexec/awg-split}
# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. "$LIB/common.sh"

die() { echo "$*" >&2; exit 2; }

IFACE=''
MODE='split'
V4=''
V6=''
SRC=''
SRC6=''
BLOCK_V6=''

while [ $# -gt 0 ]; do
	case "$1" in
		--iface) IFACE=$2; shift 2 ;;
		--mode)  MODE=$2; shift 2 ;;
		--v4)    V4=$2; shift 2 ;;
		--v6)    V6=$2; shift 2 ;;
		--src)   SRC=$2; shift 2 ;;
		--src6)  SRC6=$2; shift 2 ;;
		--block-v6) BLOCK_V6=$2; shift 2 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

[ -n "$IFACE" ] || die "missing --iface"
case "$MODE" in
	split|global) : ;;
	*) die "invalid mode: $MODE" ;;
esac
case "$BLOCK_V6" in
	''|0|1) : ;;
	*) die "invalid --block-v6: $BLOCK_V6" ;;
esac
# A policy that names a connection which does not exist is rejected by pbr on
# every start, and the page cannot tell that from an empty split list. Say it
# here, where the message can reach the button that was pressed.
uci -q get "network.$IFACE" >/dev/null 2>&1 || die "no such connection: $IFACE"

# Every prefix the page sends is already a valid CIDR; this is the barrier for a
# caller that is not the page. A stray token would otherwise end up in the nft
# rule list, where pbr's error is a log line nobody reads.
check_prefix() {
	case "$1" in
		''|*[!0-9A-Fa-f:./]*) die "invalid destination: $1" ;;
	esac
}
set -f
for d in $V4 $V6 $SRC $SRC6; do
	check_prefix "$d"
done
set +f
case "$V4$V6$SRC$SRC6" in
	*' '*|*'	'*) die "invalid destination: whitespace inside a prefix" ;;
esac

# uci refuses to create a section in a config file that does not exist yet, and
# an upgraded or hand-cleaned system may have lost the default one.
[ -f /etc/config/awgsplit ] || touch /etc/config/awgsplit 2>/dev/null || true

POLICY=awgsplit_main
has_v6=0
if [ -n "$V6" ] || [ -n "$SRC6" ]; then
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
# An older page does not send the IPv6 guard; keep what the router had.
OLD_BLOCK_V6=$(uci -q get awgsplit.main.block_v6 || true)
[ -n "$BLOCK_V6" ] || BLOCK_V6=$OLD_BLOCK_V6
[ -n "$BLOCK_V6" ] || BLOCK_V6=0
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
uci set awgsplit.main.block_v6="$BLOCK_V6"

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
# The device side, kept next to the destination list so a re-apply does not
# lose it: the page sends both every time, a scripted caller that omits it
# means "every device".
printf '%s\n' "$SRC" | while IFS= read -r d; do
	[ -n "$d" ] || continue
	uci add_list "awgsplit.rules.src=$d"
done
printf '%s\n' "$SRC6" | while IFS= read -r d; do
	[ -n "$d" ] || continue
	uci add_list "awgsplit.rules.src6=$d"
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

# The source side. An empty list is pbr's own meaning for "any source", so the
# policy keeps covering the whole LAN; a non-empty one narrows it to those
# devices, which is also how all-traffic mode becomes "these devices only".
printf '%s\n' "$SRC" | while IFS= read -r d; do
	[ -n "$d" ] || continue
	uci add_list "pbr.$POLICY.src_addr=$d"
done
printf '%s\n' "$SRC6" | while IFS= read -r d; do
	[ -n "$d" ] || continue
	uci add_list "pbr.$POLICY.src_addr=$d"
done

uci set pbr.config.enabled=1
uci set pbr.config.strict_enforcement=1
if [ "$has_v6" = 1 ]; then
	uci set pbr.config.ipv6_enabled=1
fi
# The whitelist pbr needs for a protocol it does not recognise lives in
# common.sh, because the watchdog and the add/remove helpers need it too.
sync_supported_ifaces

# The IPv6 guard. A split list with only IPv4 destinations leaves the same
# sites reachable over IPv6 straight through the WAN, which is a leak the
# address-based policy cannot see. The option is off by default - a household
# with native IPv6 may want that traffic outside the tunnel - and is managed as
# one fw4 rule so it survives a firewall reload and is easy to remove.
sync_v6_guard() {
	local want="$1" changed=0
	if [ "$want" != 1 ]; then
		if uci -q get firewall.awgsplit_v6 >/dev/null 2>&1; then
			uci -q delete firewall.awgsplit_v6
			changed=1
		fi
	elif [ "$(uci -q get firewall.awgsplit_v6.family 2>/dev/null || true)" != 'ipv6' ] || \
	     [ "$(uci -q get firewall.awgsplit_v6.target 2>/dev/null || true)" != 'REJECT' ] || \
	     [ "$(uci -q get firewall.awgsplit_v6.proto 2>/dev/null || true)" != 'all' ]; then
		uci -q delete firewall.awgsplit_v6 2>/dev/null || true
		uci set firewall.awgsplit_v6=rule
		uci set firewall.awgsplit_v6.name='awgsplit-v6-guard'
		uci set firewall.awgsplit_v6.family='ipv6'
		uci set firewall.awgsplit_v6.proto='all'
		uci set firewall.awgsplit_v6.src='lan'
		uci set firewall.awgsplit_v6.dest='wan'
		uci set firewall.awgsplit_v6.target='REJECT'
		changed=1
	fi
	if [ "$changed" = 1 ]; then
		uci commit firewall
		if [ -x /etc/init.d/firewall ]; then
			/etc/init.d/firewall reload >/dev/null 2>&1 || true
		fi
	fi
}

V6_WANT=0
if [ "$MODE" = 'split' ] && [ -z "$V6" ] && [ "$BLOCK_V6" = '1' ] && \
   [ "$(uci -q get awgsplit.main.fail_open 2>/dev/null || true)" != '1' ]; then
	V6_WANT=1
fi
sync_v6_guard "$V6_WANT"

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
# The next boot needs a guard that matches the list just applied; fw4 loads it
# before pbr starts. This is a file write only - pbr is handling the policy now.
"$LIB/guard.sh" --write >/dev/null 2>&1 || true
# The resolver follows the tunnel that now carries traffic. dns.sh decides
# whether it can (the option is on, the tunnel is healthy, its file carried a
# DNS line) and is a no-op otherwise.
"$LIB/dns.sh" --apply >/dev/null 2>&1 || true
echo "ok $MODE via $IFACE"
