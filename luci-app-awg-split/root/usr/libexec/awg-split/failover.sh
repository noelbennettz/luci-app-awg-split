#!/bin/sh
# shellcheck disable=SC3043  # 'local' is part of busybox ash, which is what OpenWrt runs
# Keep the split-routing policy pointed at the first tunnel that is alive AND
# forwarding, restart tunnels that stop working, and keep the router's name
# lookups on the same connection.
#
# Two questions per round, per connection:
#   - healthy(): is the interface up and its handshake fresh? (common.sh)
#   - probe_ok(): does a packet sent into the tunnel come back? (common.sh)
# A tunnel is usable only when both pass. Two probe failures in a row demote it,
# so one lost DNS answer does not cause a failover.
#
# A tunnel that stays unusable is restarted with exponential backoff. The
# endpoint name is resolved again first: if it now points somewhere else, the
# restart happens immediately instead of waiting out the backoff. A manual
# Disconnect leaves a marker in tmpfs and suppresses recovery until Connect.
#
# Behaviour kept from the previous version:
#   - degrade only after two consecutive rounds with no usable tunnel
#   - come back only after one usable round AND recover_after seconds since the
#     last switch, so a flapping server does not cause a reload every round
#   - all down: fail_open=1 leaves the policy disabled (traffic goes out WAN),
#     fail_open=0 keeps the policy enabled pointing at a dead tunnel, so the
#     listed destinations are dropped instead of leaking
#   - pbr is reloaded only when the chosen state actually changes
#   - DNS follows the tunnel that ends up carrying traffic; with no tunnel it
#     follows fail_open (see dns.sh)
#
# --once runs a single round and exits. Tests use it, and so does anyone who
# wants to see what the watchdog would do right now without waiting.
set -u

POLICY=awgsplit_main
LIB=${AWGSPLIT_DIR:-/usr/libexec/awg-split}
# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. "$LIB/common.sh"

PBR_INIT=${PBR_INIT:-/etc/init.d/pbr}
DNS_HELPER="$LIB/dns.sh"

log() { logger -t awgsplit "$*"; }

recover_after() { uci -q get awgsplit.main.recover_after || echo 60; }
fail_open() { uci -q get awgsplit.main.fail_open || echo 0; }
recover_fail() { uci -q get awgsplit.main.recover_fail || echo 2; }
recover_first() { uci -q get awgsplit.main.recover_first || echo 15; }
recover_max() { uci -q get awgsplit.main.recover_max || echo 300; }

apply_state() {
	local iface="$1" enabled="$2"
	uci set "pbr.$POLICY.interface=$iface"
	uci set "pbr.$POLICY.enabled=$enabled"
	# A tunnel added since the last Apply is not in pbr's whitelist yet, and a
	# policy that names an unknown interface is rejected.
	sync_supported_ifaces
	"$PBR_INIT" reload >/dev/null 2>&1 || true
	# The page says "switched 3 minutes ago" from this, which is the only sign
	# a user gets that failover did something while they were not looking.
	state_set_num last_switch "$(date +%s)"
	log "policy -> $iface (enabled=$enabled)"
}

# Seconds to wait after the Nth restart attempt: first, 2x, 4x, ... capped.
backoff_delay() {
	local attempts="$1" delay n exp
	exp=$((attempts - $(recover_fail)))
	[ "$exp" -lt 0 ] && exp=0
	[ "$exp" -gt 8 ] && exp=8
	delay=$(recover_first)
	n=0
	while [ "$n" -lt "$exp" ]; do
		delay=$((delay * 2))
		n=$((n + 1))
	done
	[ "$delay" -gt "$(recover_max)" ] && delay=$(recover_max)
	echo "$delay"
}

# A restart is the only way to make the proto handler resolve the endpoint name
# again, so this also covers a server whose address moved.
recover_iface() {
	local iface="$1"
	log "restarting $iface"
	# Counted for the page: a server that needs restarting every few minutes is
	# a different problem from one that dropped once.
	state_set_num "restarts.$iface" \
		"$(( $(state_get_num "restarts.$iface") + 1 ))"
	ifdown "$iface" >/dev/null 2>&1 || true
	sleep 1
	ifup "$iface" >/dev/null 2>&1 || true
}

# Did the endpoint name start resolving somewhere else? Only names can move;
# an address in the configuration is used as written.
endpoint_moved() {
	local iface="$1" sec host resolved current
	sec=$(peer_section "$iface") || return 1
	host=$(uci -q get "network.$sec.endpoint_host" 2>/dev/null || true)
	[ -n "$host" ] || return 1
	is_ip "$host" && return 1
	resolved=$(resolve_host "$host" || true)
	[ -n "$resolved" ] || return 1
	current=$(endpoint_address "$(current_endpoint "$iface")")
	[ -n "$current" ] && [ "$resolved" != "$current" ] || return 1
	log "endpoint of $iface moved: $current -> $resolved"
	return 0
}

CURRENT_IFACE=$(uci -q get "pbr.$POLICY.interface" || true)
CURRENT_ENABLED=$(uci -q get "pbr.$POLICY.enabled" || true)
FAILS=0
LAST_SWITCH=0
# Not "": the first round must converge the resolver even when the state left
# behind by the previous boot is still installed.
LAST_DNS='init'

# One round. Everything it learns about a tunnel lives in tmpfs, so a reboot
# forgets backoff and manual disconnects (which is what Disconnect promises).
round() {
	local VIA iface alive pstate pf pick now first usables attempts next
	VIA=$(uci -q get awgsplit.rules.via || true)

	if [ -z "$VIA" ]; then
		# No connection at all. Nothing may carry name lookups either.
		if [ "$LAST_DNS" != '' ]; then
			"$DNS_HELPER" --apply >/dev/null 2>&1 || true
			LAST_DNS=''
		fi
		return
	fi

	now=$(date +%s)
	pick=''
	usables=''

	for iface in $VIA; do
		alive=0
		healthy "$iface" && alive=1
		pstate=2
		if [ "$alive" = 1 ]; then
			probe_ok "$iface"
			pstate=$?
		fi

		if [ "$alive" = 1 ] && [ "$pstate" = 1 ]; then
			pf=$(( $(state_get_num "probe_fail.$iface") + 1 ))
			state_set_num "probe_fail.$iface" "$pf"
			if [ "$pf" -ge "$(probe_fail_limit)" ] && \
				[ ! -f "$(state_file "dead.$iface")" ]; then
				state_init
				: > "$(state_file "dead.$iface")"
				log "$iface handshakes but does not pass traffic; treating it as unusable"
			fi
		else
			# A handshake-dead tunnel is already handled by healthy(); a
			# probe result of 2 means "nothing to probe with", not a failure.
			state_set_num "probe_fail.$iface" 0
			rm -f "$(state_file "dead.$iface")" 2>/dev/null || true
		fi

		if [ "$alive" = 1 ] && [ ! -f "$(state_file "dead.$iface")" ]; then
			usables="$usables $iface"
			[ -z "$pick" ] && pick=$iface
			state_set_num "attempts.$iface" 0
			state_set_num "next.$iface" 0
		fi
	done

	if [ -n "$pick" ]; then
		FAILS=0
		if [ "$CURRENT_ENABLED" != "1" ]; then
			# Coming back from a total outage. The service was gone, so this is
			# not a choice between two working tunnels: restore immediately
			# instead of waiting out recover_after, which only exists to stop a
			# flapping pair from being swapped every round.
			apply_state "$pick" 1
			CURRENT_IFACE=$pick
			CURRENT_ENABLED=1
			LAST_SWITCH=$now
			log "back online via $pick"
		elif [ "$pick" != "$CURRENT_IFACE" ]; then
			# Both are alive; only move when the higher-priority one has been
			# usable for long enough.
			if [ $((now - LAST_SWITCH)) -ge "$(recover_after)" ]; then
				apply_state "$pick" 1
				CURRENT_IFACE=$pick
				LAST_SWITCH=$now
			fi
		fi
	else
		FAILS=$((FAILS + 1))
		if [ "$FAILS" -ge 2 ]; then
			if [ "$(fail_open)" = "1" ]; then
				# Traffic may still use the WAN: the policy must stop matching.
				if [ "$CURRENT_ENABLED" != "0" ]; then
					apply_state "$CURRENT_IFACE" 0
					CURRENT_ENABLED=0
					LAST_SWITCH=$now
				fi
			else
				# Fail closed: keep matching, point at a dead tunnel so the
				# listed destinations are dropped rather than leak.
				first=$(echo "$VIA" | awk '{print $1}')
				if [ "$CURRENT_ENABLED" != "1" ] || \
					[ "$CURRENT_IFACE" != "$first" ]; then
					apply_state "$first" 1
					CURRENT_IFACE=$first
					CURRENT_ENABLED=1
					LAST_SWITCH=$now
				fi
			fi
		fi
	fi

	# Name lookups follow the connection that carries traffic, and follow
	# fail_open when none does. dns.sh returns at once when the state already
	# matches.
	if [ "$pick" != "$LAST_DNS" ]; then
		"$DNS_HELPER" --apply >/dev/null 2>&1 || true
		LAST_DNS=$pick
	fi

	# An endpoint name can change without this page being involved (the
	# Advanced form, a hand edit). Converge the WAN forwarders every round; the
	# helper is a no-op unless the set really changed, so this does not restart
	# dnsmasq in the steady state.
	"$DNS_HELPER" --sync-endpoints >/dev/null 2>&1 || true

	# Restart what cannot carry traffic, after the policy has moved away from
	# it. A tunnel the user disconnected by hand is left alone, and so is a
	# tunnel that cannot be reached because the WAN itself is gone: an outage
	# must not stretch the backoff past the moment the internet returns.
	for iface in $VIA; do
		case " $usables " in
			*" $iface "*) continue ;;
		esac
		manual_down "$iface" && continue
		wan_up || continue

		attempts=$(( $(state_get_num "attempts.$iface") + 1 ))
		state_set_num "attempts.$iface" "$attempts"
		[ "$attempts" -lt "$(recover_fail)" ] && continue

		next=$(state_get_num "next.$iface")
		if [ "$next" -gt 0 ] && [ "$now" -lt "$next" ]; then
			# A moved endpoint is new information: restart now, not after the
			# backoff that exists for a server which is simply down.
			endpoint_moved "$iface" || continue
		fi

		recover_iface "$iface"
		state_set_num "next.$iface" "$((now + $(backoff_delay "$attempts")))"
	done
}

case "${1:-}" in
	--once)
		round
		exit 0
		;;
	--wan-up)
		# The uplink just came back. Forget the outage: without this, the
		# backoff that grew while there was nothing to connect to would delay
		# the reconnect by up to recover_max seconds after the internet is
		# already there again. `attempts` is set to one short of the restart
		# threshold so this round restarts a tunnel that is still unusable,
		# while a healthy one is simply kept.
		limit=$(recover_fail)
		case "$limit" in
			''|*[!0-9]*) limit=2 ;;
		esac
		[ "$limit" -gt 0 ] || limit=1
		for iface in $(uci -q get awgsplit.rules.via 2>/dev/null || true); do
			state_set_num "attempts.$iface" "$((limit - 1))"
			state_set_num "next.$iface" 0
			state_set_num "probe_fail.$iface" 0
			rm -f "$(state_file "dead.$iface")" 2>/dev/null || true
		done
		round
		exit 0
		;;
	'')
		;;
	*)
		echo 'usage: failover.sh [--once|--wan-up]' >&2
		exit 2
		;;
esac

while true; do
	round
	sleep "$(interval)"
done
