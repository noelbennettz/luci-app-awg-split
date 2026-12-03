#!/bin/sh
# shellcheck disable=SC3043  # 'local' is part of busybox ash, which is what OpenWrt runs
# Keep the split-routing policy pointed at the first tunnel that is actually
# alive, and keep the router's name lookups on the same connection.
#
# Health is the handshake age alone, defined once in common.sh. A stronger
# end-to-end probe (HTTP through the tunnel) needs a /32 route and curl in the
# image; it is deliberately not part of this version, so a tunnel that
# handshakes but forwards nothing is not detected yet.
#
# Behaviour:
#   - degrade only after two consecutive rounds with no healthy tunnel
#   - come back only after one healthy round AND recover_after seconds since the
#     last switch (so a flapping server does not cause a reload every round)
#   - all down: fail_open=1 leaves the policy disabled (traffic goes out WAN),
#     fail_open=0 keeps the policy enabled pointing at a dead tunnel, so the
#     listed destinations are dropped instead of leaking
#   - pbr is reloaded only when the chosen state actually changes
#   - DNS follows the tunnel that ends up carrying traffic. When none does,
#     dns.sh keeps it inside the tunnel unless fail_open=1 asked traffic (and
#     therefore lookups) to use the WAN instead
set -u

POLICY=awgsplit_main

# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. /usr/libexec/awg-split/common.sh

log() { logger -t awgsplit "$*"; }

recover_after() { uci -q get awgsplit.main.recover_after || echo 60; }
fail_open() { uci -q get awgsplit.main.fail_open || echo 0; }

apply_state() {
	local iface="$1" enabled="$2"
	uci set "pbr.$POLICY.interface=$iface"
	uci set "pbr.$POLICY.enabled=$enabled"
	# A tunnel added since the last Apply is not in pbr's whitelist yet, and a
	# policy that names an unknown interface is rejected.
	sync_supported_ifaces
	/etc/init.d/pbr reload >/dev/null 2>&1 || true
	log "policy -> $iface (enabled=$enabled)"
}

CURRENT_IFACE=$(uci -q get "pbr.$POLICY.interface" || true)
CURRENT_ENABLED=$(uci -q get "pbr.$POLICY.enabled" || true)
FAILS=0
LAST_SWITCH=0
# Not "": the first round must converge the resolver even when the state left
# behind by the previous boot is still installed.
LAST_DNS='init'

while true; do
	VIA=$(uci -q get awgsplit.rules.via || true)

	if [ -z "$VIA" ]; then
		# No connection at all. Nothing may carry name lookups either, so the
		# resolver is put back on the WAN instead of pointing into a policy
		# that no longer exists.
		if [ "$LAST_DNS" != '' ]; then
			/usr/libexec/awg-split/dns.sh --apply >/dev/null 2>&1 || true
			LAST_DNS=''
		fi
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

	# Name lookups follow the connection that carries traffic, and go back to
	# the WAN when none does. dns.sh returns at once when the state already
	# matches, so this is one uci read per round in the common case.
	if [ "$pick" != "$LAST_DNS" ]; then
		/usr/libexec/awg-split/dns.sh --apply >/dev/null 2>&1 || true
		LAST_DNS=$pick
	fi

	sleep "$(interval)"
done
