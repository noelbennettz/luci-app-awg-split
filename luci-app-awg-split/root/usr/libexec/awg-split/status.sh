#!/bin/sh
# Is the routing engine actually running, how many entries does the list have,
# and did pbr install the policy?
#
# "running" is not enough: pbr logs "Failed to set up any gateway" while its
# init script still exits 0. The generated nft file is the only place that says
# whether our policy reached the ruleset, and pbr's status file says whether the
# last run had errors. Both are consulted, so the page can avoid claiming that
# destinations are routed when they are not.
#
# Output: {"running":0|1,"rules":N,"applied":0|1,"wan":0|1,"dns":0|1,"dead":"..."}
set -u

LIB=${AWGSPLIT_DIR:-/usr/libexec/awg-split}
# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. "$LIB/common.sh"

running=0
/etc/init.d/pbr status >/dev/null 2>&1 && running=1

v4=$(uci -q get awgsplit.rules.dest 2>/dev/null || true)
v6=$(uci -q get awgsplit.rules.dest6 2>/dev/null || true)
# A kept list with no policy (the tunnel that carried it was removed) is not
# active; counting it would claim rules that pbr does not have. The same goes
# for all-traffic mode: the list is kept for later, but 0.0.0.0/0 + ::/0 is what
# the policy actually routes, not the entries in the box.
if ! uci -q get pbr.awgsplit_main >/dev/null 2>&1 || \
	[ "$(uci -q get awgsplit.main.mode)" != 'split' ]; then
	v4=''
	v6=''
fi
# shellcheck disable=SC2086  # word splitting is the point: count the entries
set -- $v4 $v6
rules=$#

applied=0
for nft in /var/run/pbr.nft /usr/share/nftables.d/ruleset-post/30-pbr.nft; do
	if [ -f "$nft" ] && grep -q 'comment "awgsplit_main"' "$nft"; then
		applied=1
		break
	fi
done

# A stale nft file from the previous run must not look applied after pbr failed.
if [ "$applied" = 1 ] && command -v jsonfilter >/dev/null 2>&1 && \
	[ -s /dev/shm/pbr.status.json ]; then
	errs=$(jsonfilter -i /dev/shm/pbr.status.json -e '@.errors[*]' 2>/dev/null | wc -l)
	[ "$errs" -gt 0 ] && applied=0
fi

# Are the router's own name lookups going through the tunnel right now? Both
# halves have to be in place: a resolver server installed on dnsmasq, and a
# kernel route to it via the connection dns.sh picked. The connection also has
# to be healthy: with the route still in place but no handshake, lookups time
# out, and claiming they are "going through" would be the same kind of lie as
# claiming traffic is routed when pbr never applied the policy.
dns=0
dns_iface=$(uci -q get awgsplit.dns.iface 2>/dev/null || true)
dns_server=$(uci -q get awgsplit.dns.server 2>/dev/null | awk '{print $1}')
if [ -n "$dns_iface" ] && [ -n "$dns_server" ] && \
	[ "$(uci -q get dhcp.@dnsmasq[0].noresolv 2>/dev/null || true)" = '1' ] && \
	healthy "$dns_iface" && \
	[ ! -f "$(state_file "dead.$dns_iface")" ] && \
	ip route get "$dns_server" 2>/dev/null | grep -q "dev $dns_iface"; then
	dns=1
fi

# Name lookups are refused on purpose: no connection declared a DNS server and
# the DNS fallback is off. Reported so the page can say that instead of "no
# connection is carrying traffic".
dns_blocked=0
if [ "$(uci -q get awgsplit.dns.blocked 2>/dev/null || true)" = '1' ] && \
	[ "$(uci -q get 'dhcp.@dnsmasq[0].noresolv' 2>/dev/null || true)" = '1' ]; then
	dns_blocked=1
fi

# Tunnels the watchdog demoted after a probe failed: the interface may be up
# with a fresh handshake, but traffic is not getting through. The page says so
# instead of showing a green "Connected".
dead=''
for f in "$(state_dir)"/dead.*; do
	[ -f "$f" ] || continue
	dead="$dead ${f##*/dead.}"
done
dead=${dead# }

# Tunnels the user took down by hand. "Not connected" would describe a broken
# tunnel; these are working ones that somebody switched off, and they come back
# at the next restart, which is what the page says.
manual=''
for f in "$(state_dir)"/manual.*; do
	[ -f "$f" ] || continue
	manual="$manual ${f##*/manual.}"
done
manual=${manual# }

# The probe's round-trip time per tunnel, in milliseconds with one decimal, and
# how often the watchdog has restarted it. Both are whatever the last round
# measured: a number that is not current is worse than none, so a failed probe
# clears it.
rtt=''
restarts=''
for f in "$(state_dir)"/rtt.* "$(state_dir)"/restarts.*; do
	[ -f "$f" ] || continue
	key=${f##*/}
	name=${key#*.}
	value=$(cat "$f" 2>/dev/null || true)
	case "$value" in
		''|*[!0-9.]*) continue ;;
	esac
	# 0 and 0.0 both mean "not measured"; awk does the comparison because
	# busybox test has no floating point.
	awk -v v="$value" 'BEGIN { exit !(v > 0) }' || continue
	case "$key" in
		rtt.*) rtt="$rtt $name=$value" ;;
		restarts.*) restarts="$restarts $name=$value" ;;
	esac
done
rtt=${rtt# }
restarts=${restarts# }
last_switch=$(state_get_num last_switch)

# Does the router itself have an uplink? The page needs this to tell "the VPN
# is down" apart from "there is no internet at all": the first is a failover,
# the second is the WAN's problem, and the same sentence for both is what made
# the failover options look broken.
wan=0
wan_up && wan=1

printf '{"running":%d,"rules":%d,"applied":%d,"wan":%d,"dns":%d,"dns_blocked":%d,"dead":"%s","manual":"%s","rtt":"%s","restarts":"%s","last_switch":%d}\n' \
	"$running" "$rules" "$applied" "$wan" "$dns" "$dns_blocked" "$dead" "$manual" "$rtt" "$restarts" "$last_switch"
