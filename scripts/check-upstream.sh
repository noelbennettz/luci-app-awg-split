#!/bin/sh
# Contract test against the upstream packages this app is built on.
#
# Everything here is an interface we do not own: the UCI option names that
# luci-proto-amneziawg exposes, and the pbr options our apply.sh writes. If
# upstream renames one of them, this app does not fail loudly - it silently
# writes an option nothing reads. This script turns each of those assumptions
# into a check, so the breakage shows up here (seconds) instead of on a router
# (weeks).
#
# It downloads two files and greps them; no build, no compiler, no root.
#
# Usage: scripts/check-upstream.sh [--awg-ref REF] [--pbr-ref REF]
set -eu

AWG_URL=${AWG_URL:-https://raw.githubusercontent.com/Slava-Shchipunov/awg-openwrt/master/amneziawg-tools/files/amneziawg.sh}
PBR_URL=${PBR_URL:-https://raw.githubusercontent.com/mossdef-org/pbr/1.2.2/files/etc/init.d/pbr}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fetch() {
	if ! curl -fsSL --max-time 60 -o "$2" "$1"; then
		echo "::error::could not download $1" >&2
		exit 2
	fi
}

echo "fetching upstream sources..."
fetch "$AWG_URL" "$tmp/amneziawg.sh"
fetch "$PBR_URL" "$tmp/pbr"

fail=0
check() {
	# $1 file, $2 pattern (extended regex), $3 what it is
	if grep -Eq "$2" "$1"; then
		echo "  ok    $3"
	else
		echo "  MISSING $3"
		fail=$((fail + 1))
	fi
}

# The option name quoted somewhere in the file. Looser than check(), because pbr
# reads policy and global options in a few different shapes; it catches a rename,
# which is the failure mode that would silently disable us.
check_opt() {
	if grep -Fq "'$2'" "$1" || grep -Fq "\"$2\"" "$1"; then
		echo "  ok    $3"
	else
		echo "  MISSING $3"
		fail=$((fail + 1))
	fi
}

echo
echo "luci-proto-amneziawg: the UCI options our importer writes"
# The netifd handler declares every option with proto_config_add_*; if one of
# these disappears, awgMap in overview.js writes into the void.
for opt in \
	awg_jc awg_jmin awg_jmax \
	awg_s1 awg_s2 awg_s3 awg_s4 \
	awg_h1 awg_h2 awg_h3 awg_h4 \
	awg_i1 awg_i2 awg_i3 awg_i4 awg_i5 \
	awg_header_protection_key awg_content_padding_addition \
	awg_rekey_after_time awg_rekey_timeout awg_reject_after_time \
	awg_keepalive_timeout awg_max_handshake_attempts \
	awg_random_trailers awg_disable_cookies
do
	check "$tmp/amneziawg.sh" "proto_config_add_[a-z_]+ \"${opt}\"" "$opt"
done

echo
echo "luci-proto-amneziawg: the handler itself (run as a netifd protocol)"
check "$tmp/amneziawg.sh" 'proto_amneziawg_setup\(\)' 'proto_amneziawg_setup()'
check "$tmp/amneziawg.sh" 'add_protocol amneziawg' 'add_protocol amneziawg'
check "$tmp/amneziawg.sh" 'route_allowed_ips' 'peer route_allowed_ips option'

echo
echo "pbr: the policy options apply.sh writes"
for opt in interface enabled name; do
	check_opt "$tmp/pbr" "$opt" "policy $opt"
done
# dest_addr is read into a variable and passed around, never as a quoted option
# name; a rename would still remove this spelling entirely.
check "$tmp/pbr" 'dest_addr' 'policy dest_addr'
# The device side of the same policy: the page's "only these devices".
check "$tmp/pbr" 'src_addr' 'policy src_addr'

echo
echo "pbr: the global options apply.sh writes"
for opt in enabled strict_enforcement supported_interface ipv6_enabled; do
	check_opt "$tmp/pbr" "$opt" "config $opt"
done

echo
echo "pbr: the behaviour we work around"
# is_wg() only accepts a protocol whose name starts with "wireguard", which is
# why every helper whitelists awg interfaces in supported_interface (common.sh).
# If this ever learns about amneziawg, the whitelist becomes redundant but
# harmless.
check "$tmp/pbr" 'is_wg\(\)' 'is_wg()'
check "$tmp/pbr" 'wireguard' 'wireguard is the accepted protocol prefix'
# status.sh/UI read the policy's live interface from this option.
check "$tmp/pbr" 'supported_interface' 'supported_interface is read'

echo
echo "pbr: the status files this app reads"
# status.sh looks for our policy comment in the generated nft file and for
# errors in pbr's status JSON; both paths are upstream details, not ours.
check "$tmp/pbr" 'nftTempFile="/var/run/' 'nft temp file under /var/run'
check "$tmp/pbr" 'runningStatusFile="/dev/shm/' 'status JSON under /dev/shm'
check "$tmp/pbr" 'comment' 'policy rules carry a comment'

echo
if [ "$fail" -ne 0 ]; then
	echo "::error::$fail upstream interface(s) changed or disappeared"
	exit 1
fi
echo "OK: every upstream interface this app depends on is still there"
