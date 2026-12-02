#!/bin/sh
# shellcheck disable=SC3043  # 'local' is part of busybox ash, which is what OpenWrt runs
# Keep the split-routing policy pointed at the first tunnel that is actually
# alive.
#
# Health is the handshake age alone. That is the one signal a peer cannot fake by
# filtering ICMP, and a tunnel with a fresh handshake is alive by definition. A
# stronger end-to-end probe (HTTP 204 through the tunnel) needs a /32 route and
# curl in the image; it is deliberately not part of this version, so a tunnel
# that handshakes but forwards nothing is not detected yet.
#
# Behaviour:
#   - degrade only after two consecutive rounds with no healthy tunnel
#   - come back only after one healthy round AND recover_after seconds since the
#     last switch (so a flapping server does not cause a reload every round)
#   - all down: fail_open=1 leaves the policy disabled (traffic goes out WAN),
#     fail_open=0 keeps the policy enabled pointing at a dead tunnel, so the
#     listed destinations are dropped instead of leaking
#   - pbr is reloaded only when the chosen state actually changes
set -u

POLICY=awgsplit_main

log() { logger -t awgsplit "$*"; }

interval() { uci -q get awgsplit.main.probe_interval || echo 30; }
recover_after() { uci -q get awgsplit.main.recover_after || echo 60; }
fail_open() { uci -q get awgsplit.main.fail_open || echo 0; }
# How old a handshake may be before the tunnel counts as dead. 180 s is the
# default; it is configurable so a test can shorten it instead of waiting three
# minutes for a broken tunnel to be noticed.
stale_limit() { uci -q get awgsplit.main.probe_stale || echo 180; }

healthy() {
	local iface="$1" hs now age limit
	[ "$(ubus call "network.interface.$iface" status 2>/dev/null \
		| jsonfilter -e '@.up' 2>/dev/null)" = "true" ] || return 1
	hs=$(awg show "$iface" latest-handshakes 2>/dev/null | awk 'NR==1 {print $2}')
	case "$hs" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ "$hs" -gt 0 ] || return 1
	now=$(date +%s)
	age=$((now - hs))
	limit=$(stale_limit)
	[ "$limit" -lt "$(( $(interval) * 3 ))" ] && limit=$(( $(interval) * 3 ))
	[ "$age" -lt "$limit" ]
}

apply_state() {
	local iface="$1" enabled="$2"
	uci set "pbr.$POLICY.interface=$iface"
	uci set "pbr.$POLICY.enabled=$enabled"
	uci commit pbr
	/etc/init.d/pbr reload >/dev/null 2>&1 || true
	log "policy -> $iface (enabled=$enabled)"
}

CURRENT_IFACE=$(uci -q get "pbr.$POLICY.interface" || true)
CURRENT_ENABLED=$(uci -q get "pbr.$POLICY.enabled" || true)
FAILS=0
LAST_SWITCH=0

while true; do
	VIA=$(uci -q get awgsplit.rules.via || true)

	if [ -z "$VIA" ]; then
		sleep "$(interval)"
		continue
	fi

	pick=''
	for iface in $VIA; do
		if healthy "$iface"; then
			pick=$iface
			break
		fi
	done

	now=$(date +%s)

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
				if [ "$CURRENT_ENABLED" != "1" ] || [ "$CURRENT_IFACE" != "$first" ]; then
					apply_state "$first" 1
					CURRENT_IFACE=$first
					CURRENT_ENABLED=1
					LAST_SWITCH=$now
				fi
			fi
		fi
	fi

	sleep "$(interval)"
done
