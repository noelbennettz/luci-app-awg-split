#!/bin/sh
# Functional tests for the helpers behind the page.
#
# No router, no root, no kernel module: every command the scripts call is a
# fake in PATH, and the clock is a file. This covers the parts that are easy to
# get wrong and hard to see in a VM:
#
#   - probe_ok(): ICMP, DNS fallback, and "nothing to probe with"
#   - failover: a handshaking tunnel that fails the probe is demoted after
#     probe_fail rounds and the next usable tunnel takes over
#   - recovery: restart only after recover_fail rounds, with exponential backoff
#   - a WAN outage does not stretch the backoff, and a returning WAN kicks a round
#   - the leak guard refuses to let the list leave by the WAN
#   - a manual disconnect is not undone by recovery
#   - a moved endpoint restarts the tunnel before the backoff expires
#   - endpoint names are resolved through the WAN, never through the tunnel
#   - dns.sh: tunnel resolver, refusal without a fallback, forwarder lifecycle
#   - status.sh: what the page shows (demoted tunnels, refused lookups)
#   - diag.sh: every verdict the diagnosis can reach
#   - link.sh: the manual-disconnect marker
#   - add.sh: nothing a caller did not produce reaches uci, and the client's
#     name for the server becomes a display name
#   - apply.sh: the device side of the policy, and what it refuses
#   - resolve.sh: names become addresses through the WAN, one line per name
#
# Usage: ./tests/run.sh
# shellcheck disable=SC1091  # common.sh is sourced from a temp dir at runtime
set -u

HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
REPO=$(dirname "$HERE")
PKG="$REPO/luci-app-awg-split/root/usr/libexec/awg-split"

TMP=${TMPDIR:-/tmp}/awgsplit-tests.$$
STATE="$TMP/state"
DB="$TMP/uci.db"
mkdir -p "$TMP/bin" "$STATE" "$TMP/lib"
trap 'rm -rf "$TMP"' EXIT INT TERM

cp "$HERE"/fakes/* "$TMP/bin/"
chmod +x "$TMP/bin/"*
cp "$PKG/common.sh" "$TMP/lib/common.sh"
cat > "$TMP/lib/dns.sh" <<'EOF'
#!/bin/sh
# Records what the watchdog asks the resolver to do.
echo "dns $*" >> "${STATE:?}/dns.log"
EOF
chmod +x "$TMP/lib/dns.sh"
cat > "$TMP/pbr" <<'EOF'
#!/bin/sh
echo "pbr $*" >> "${STATE:?}/pbr.log"
EOF
chmod +x "$TMP/pbr"

# A dnsmasq init script that behaves like the real one until a test asks for a
# restart that leaves the daemon dead - the failure mode that used to take the
# LAN's resolver down with it.
cat > "$TMP/dnsmasq.init" <<'EOF'
#!/bin/sh
if [ "$(cat "${STATE:?}/break-dnsmasq" 2>/dev/null || echo 0)" = 1 ]; then
	echo 0 > "$STATE/dnsmasq.alive"
fi
exit 0
EOF
chmod +x "$TMP/dnsmasq.init"

export PATH="$TMP/bin:$PATH"
export STATE UCI_DB="$DB" AWGSPLIT_STATE="$STATE" AWGSPLIT_DIR="$TMP/lib" \
	PBR_INIT="$TMP/pbr" AWGSPLIT_RESOLV_CONF="$TMP/resolv.auto" \
	DNSMASQ_INIT="$TMP/dnsmasq.init" AWGSPLIT_GUARD_FILE="$TMP/guard.nft" \
	AWGSPLIT_NFT="$TMP/bin/nft"
: > "$DB"

FAILED=0
ok() { printf 'ok - %s\n' "$*"; }
not_ok() { printf 'not ok - %s\n' "$*"; FAILED=1; }
check() {
	if [ "$2" = "$3" ]; then
		ok "$1 ($2)"
	else
		not_ok "$1: got '$2', want '$3'"
	fi
}
check_file() {
	if [ -f "$1" ]; then ok "$2"; else not_ok "$2 (missing $1)"; fi
}
check_no_file() {
	if [ ! -f "$1" ]; then ok "$2"; else not_ok "$2 (found $1)"; fi
}
count_lines() {
	if [ -f "$1" ]; then wc -l < "$1"; else echo 0; fi
}

uci_set() { "$TMP/bin/uci" set "$1=$2"; }
uci_get() { "$TMP/bin/uci" -q get "$1" 2>/dev/null || true; }

reset_all() {
	: > "$DB"
	rm -rf "${STATE:?}"/* 2>/dev/null || true
	# dnsmasq is alive and survives a restart unless a test says otherwise; the
	# two files are what tests/fakes/pgrep and the stub init script read.
	echo 1 > "$STATE/dnsmasq.alive"
	rm -f "$STATE/break-dnsmasq"
	printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$TMP/resolv.auto"
	# The router has an uplink unless a test removes this file.
	printf 'default via 10.0.0.1 dev wan proto static\n' > "$STATE/default.route"
	uci_set network.lan.device br-lan
	rm -f "$TMP/guard.nft"
	uci_set awgsplit.main.probe_fail 2
	uci_set awgsplit.main.probe_timeout 1
	uci_set awgsplit.main.probe_interval 5
	uci_set awgsplit.main.probe_stale 60
	uci_set awgsplit.main.recover_after 0
	uci_set awgsplit.main.recover_fail 2
	uci_set awgsplit.main.recover_first 15
	uci_set awgsplit.main.recover_max 300
	uci_set awgsplit.main.fail_open 0
	uci_set awgsplit.rules.via 'awg0 awg1'
	uci_set network.awg0 interface
	uci_set network.awg0.proto amneziawg
	uci_set network.awg0peer amneziawg_awg0
	uci_set network.awg0peer.endpoint_host 10.0.0.1
	uci_set network.awg1 interface
	uci_set network.awg1.proto amneziawg
	uci_set network.awg1peer amneziawg_awg1
	uci_set network.awg1peer.endpoint_host 10.0.0.2
	echo 1000 > "$STATE/clock"
	echo true > "$STATE/up.awg0"
	echo true > "$STATE/up.awg1"
	echo 1000 > "$STATE/hs.awg0"
	echo 1000 > "$STATE/hs.awg1"
}

run_round() { sh "$PKG/failover.sh" --once; }
probe_rc() { ( . "$TMP/lib/common.sh"; probe_ok "$1" ); }
link_rc() { sh "$PKG/link.sh" "$@"; }

# ---------------------------------------------------------------------------
printf '# probe\n'
reset_all
uci_set awgsplit.dns_awg0.server 10.99.0.1
echo 1 > "$STATE/ping.awg0"
probe_rc awg0; check 'probe passes on ICMP' "$?" 0
check 'the probe keeps the round-trip time for the page' \
	"$(cat "$STATE/rtt.awg0" 2>/dev/null)" 4.3

rm -f "$STATE/ping.awg0"
{
	printf 'Server:\t\t127.0.0.1\nAddress:\t127.0.0.1:53\n\n'
	printf '** server can.t find probe.invalid: NXDOMAIN\n'
} > "$STATE/dns.10.99.0.1"
echo '10.99.0.1 dev awg0' > "$STATE/route.10.99.0.1"
probe_rc awg0; check 'probe falls back to the tunnel DNS' "$?" 0

rm -f "$STATE/dns.10.99.0.1"
probe_rc awg0; check 'probe fails when neither answers' "$?" 1

probe_rc awg1; check 'nothing to probe with is not a failure' "$?" 2

# ---------------------------------------------------------------------------
printf '# failover: a handshaking tunnel that does not forward\n'
reset_all
uci_set awgsplit.dns_awg0.server 10.99.0.1
echo '10.99.0.1 dev awg0' > "$STATE/route.10.99.0.1"

run_round
check 'first round keeps the priority tunnel' "$(uci_get pbr.awgsplit_main.interface)" awg0
check 'first round enables the policy' "$(uci_get pbr.awgsplit_main.enabled)" 1
check_no_file "$STATE/dead.awg0" 'one probe failure is tolerated'

run_round
check 'second probe failure demotes it' "$(uci_get pbr.awgsplit_main.interface)" awg1
check_file "$STATE/dead.awg0" 'the demoted tunnel is marked'
check 'resolver moved with the policy' \
	"$(grep -c '^dns --apply' "$STATE/dns.log")" 2

run_round
check 'recovery waits recover_fail rounds' "$(grep -c '^ifup awg0$' "$STATE/link.log")" 1

run_round
check 'backoff delays the next restart' "$(grep -c '^ifup awg0$' "$STATE/link.log")" 1

# ---------------------------------------------------------------------------
printf '# recovery: backoff and manual disconnect\n'
reset_all
uci_set awgsplit.rules.via awg0
echo 1 > "$STATE/hs.awg0"          # handshake from epoch 1: stale at 1000
echo 1000 > "$STATE/clock"

run_round
link_log=$(grep -c '^ifup awg0$' "$STATE/link.log" 2>/dev/null || echo 0)
check 'no restart before recover_fail rounds' "$link_log" 0

run_round
check 'first restart happens' "$(grep -c '^ifup awg0$' "$STATE/link.log")" 1
check 'first backoff is recover_first' "$(cat "$STATE/next.awg0")" 1015

echo 1005 > "$STATE/clock"
run_round
check 'still inside the backoff window' "$(grep -c '^ifup awg0$' "$STATE/link.log")" 1

echo 1016 > "$STATE/clock"
run_round
check 'second restart happens after the backoff' "$(grep -c '^ifup awg0$' "$STATE/link.log")" 2
check 'backoff doubles' "$(cat "$STATE/next.awg0")" 1076

: > "$STATE/manual.awg0"
echo 1300 > "$STATE/clock"
run_round
check 'manual disconnect is not undone' "$(grep -c '^ifup awg0$' "$STATE/link.log")" 2

# ---------------------------------------------------------------------------
printf '# recovery: endpoint name moved\n'
reset_all
uci_set awgsplit.rules.via awg0
uci_set network.awg0peer.endpoint_host example.test
echo 1 > "$STATE/hs.awg0"
echo '1.1.1.1:51820' > "$STATE/ep.awg0"
uci_set awgsplit.main.recover_first 300
echo 1000 > "$STATE/clock"

run_round
run_round
check 'first restart uses the long backoff' "$(cat "$STATE/next.awg0")" 1300

printf 'Server:\t\t127.0.0.1\nAddress:\t127.0.0.1:53\n\nName:\texample.test\nAddress:\t2.2.2.2\n' \
	> "$STATE/resolve.example.test@1.1.1.1"
echo 1010 > "$STATE/clock"
run_round
check 'a moved endpoint restarts before the backoff' "$(grep -c '^ifup awg0$' "$STATE/link.log")" 2
check 'the move is logged' "$(grep -c 'endpoint of awg0 moved: 1.1.1.1 -> 2.2.2.2' "$STATE/log")" 1

# ---------------------------------------------------------------------------
printf '# watchdog: no uplink does not stretch the backoff\n'
reset_all
uci_set awgsplit.rules.via awg0
echo 1 > "$STATE/hs.awg0"
rm -f "$STATE/default.route"

run_round
run_round
run_round
check 'a tunnel is not restarted while the router has no uplink' \
	"$(grep -c '^ifup awg0$' "$STATE/link.log" 2>/dev/null || echo 0)" 0
check_no_file "$STATE/next.awg0" 'and no backoff is recorded'

printf 'default via 10.0.0.1 dev wan proto static\n' > "$STATE/default.route"
sh "$PKG/failover.sh" --wan-up
check 'a returning uplink restarts the unusable tunnel at once' \
	"$(grep -c '^ifup awg0$' "$STATE/link.log")" 1
check 'and the backoff starts from now, not from the outage' \
	"$(cat "$STATE/next.awg0")" 1015

# A healthy tunnel is not restarted just because the WAN renewed its lease.
reset_all
uci_set awgsplit.rules.via awg0
sh "$PKG/failover.sh" --wan-up
check 'a healthy tunnel survives a WAN event' \
	"$(grep -c '^ifup awg0$' "$STATE/link.log" 2>/dev/null || echo 0)" 0

# ---------------------------------------------------------------------------
printf '# hotplug: an interface coming up asks the watchdog for a round\n'
reset_all
cat > "$TMP/failover-fake" <<'EOF'
#!/bin/sh
echo "failover $*" >> "${STATE:?}/hotplug.log"
EOF
cat > "$TMP/guard-fake" <<'EOF'
#!/bin/sh
echo "guard $*" >> "${STATE:?}/hotplug.log"
EOF
chmod +x "$TMP/failover-fake" "$TMP/guard-fake"
hotplug() {
	ACTION=$1 INTERFACE=$2 AWGSPLIT_FAILOVER="$TMP/failover-fake" \
		AWGSPLIT_GUARD="$TMP/guard-fake" \
		sh "$REPO/luci-app-awg-split/root/etc/hotplug.d/iface/90-awgsplit"
}
hotplug ifup wan
i=0
while [ "$(count_lines "$STATE/hotplug.log")" -lt 2 ] && [ "$i" -lt 20 ]; do
	sleep 1
	i=$((i + 1))
done
check 'the WAN ifup starts a watchdog round' \
	"$(grep -c '^failover --wan-up$' "$STATE/hotplug.log")" 1
check 'and rewrites the leak guard for the current WAN devices' \
	"$(grep -c '^guard --write$' "$STATE/hotplug.log")" 1

hotplug ifup wan6
i=0
while [ "$(count_lines "$STATE/hotplug.log")" -lt 4 ] && [ "$i" -lt 5 ]; do
	sleep 1
	i=$((i + 1))
done
check 'a second event within the debounce is folded' \
	"$(count_lines "$STATE/hotplug.log")" 2

hotplug ifdown wan
hotplug ifup awg0
sleep 1
check 'ifdown, and our own tunnels, are ignored' \
	"$(count_lines "$STATE/hotplug.log")" 2

# ---------------------------------------------------------------------------
printf '# leak guard: the list cannot leave by the WAN\n'
reset_all
uci_set pbr.awgsplit_main policy
uci_set pbr.awgsplit_main.interface awg0
uci_set awgsplit.rules.dest '1.2.3.0/24 10.0.0.0/8'
sh "$PKG/guard.sh" --write
check_file "$STATE/nft.loaded" 'the guard is loaded into nft'
case "$(cat "$STATE/nft.loaded")" in
	*'ip daddr { 1.2.3.0/24,10.0.0.0/8 } oifname { "wan" } counter drop'*)
		ok 'it drops the list only when it would leave by the WAN' ;;
	*) not_ok "unexpected guard: $(cat "$STATE/nft.loaded")" ;;
esac
check_file "$TMP/guard.nft" 'the same chain is kept for fw4 to load next boot'

# No WAN device means there is nowhere for the list to leak to. A saved list
# that is not applied must not block anything either.
rm -f "$STATE/default.route" "$STATE/default.route6"
sh "$PKG/guard.sh" --write
check_no_file "$TMP/guard.nft" 'no WAN means no guard file'
check_no_file "$STATE/nft.table" 'and no chain is left behind'

# The persisted file follows fail-open: with it on, the next boot must not block.
reset_all
uci_set pbr.awgsplit_main policy
uci_set awgsplit.rules.dest '1.2.3.0/24'
sh "$PKG/guard.sh" --write
check_file "$TMP/guard.nft" 'an applied list gets a guard file'
uci_set awgsplit.main.fail_open 1
sh "$PKG/guard.sh" --write
check_no_file "$TMP/guard.nft" 'fail-open removes the guard file'

# The LAN device is never in the WAN set, whether it is a bridge or a VLAN, so
# all-traffic mode cannot drop LAN-to-LAN traffic.
reset_all
uci_set pbr.awgsplit_main policy
uci_set awgsplit.rules.dest '1.2.3.0/24'
uci_set network.wan.device eth1
uci_set network.wan.proto pppoe
uci_set network.lan.device eth0.1
sh "$PKG/guard.sh" --write
case "$(cat "$TMP/guard.nft")" in
	*'oifname { "eth1", "pppoe-wan", "wan" }'*) ok 'the configured, PPPoE and default-route WAN devices are matched' ;;
	*) not_ok "unexpected WAN set: $(cat "$TMP/guard.nft")" ;;
esac
case "$(cat "$TMP/guard.nft")" in
	*'"eth0.1"'*) not_ok 'the LAN VLAN was treated as a WAN' ;;
	*) ok 'the LAN VLAN is not matched' ;;
esac

# A WAN the configuration does not name is found through its l3_device.
reset_all
uci_set pbr.awgsplit_main policy
uci_set awgsplit.rules.dest '1.2.3.0/24'
rm -f "$STATE/default.route" "$STATE/default.route6"
echo pppoe-lte > "$STATE/l3.wan"
sh "$PKG/guard.sh" --write
case "$(cat "$TMP/guard.nft")" in
	*'oifname { "pppoe-lte" }'*) ok 'the WAN l3_device from ubus is used' ;;
	*) not_ok "the l3_device was missed: $(cat "$TMP/guard.nft")" ;;
esac

# All traffic has no destination list to copy; both families are the policy.
reset_all
uci_set pbr.awgsplit_main policy
uci_set awgsplit.main.mode global
uci_set awgsplit.rules.src '192.168.1.50'
sh "$PKG/guard.sh" --write
case "$(cat "$STATE/nft.loaded" 2>/dev/null)" in
	*'ip saddr { 192.168.1.50 } ip daddr { 0.0.0.0/0 }'*) ok 'a device list narrows the IPv4 guard' ;;
	*) not_ok "no IPv4 guard: $(cat "$STATE/nft.loaded" 2>/dev/null)" ;;
esac
case "$(cat "$STATE/nft.loaded" 2>/dev/null)" in
	*'ip6 daddr { ::/0 }'*) ok 'and IPv6 is guarded too' ;;
	*) not_ok "no IPv6 guard: $(cat "$STATE/nft.loaded" 2>/dev/null)" ;;
esac

# ---------------------------------------------------------------------------
printf '# status: a WAN outage is not the same as a VPN outage\n'
reset_all
out=$(sh "$PKG/status.sh")
case "$out" in
	*'"wan":1'*) ok 'status reports the uplink' ;;
	*) not_ok "status did not report the uplink: $out" ;;
esac
rm -f "$STATE/default.route"
out=$(sh "$PKG/status.sh")
case "$out" in
	*'"wan":0'*) ok 'status reports the missing uplink' ;;
	*) not_ok "status still claimed an uplink: $out" ;;
esac
# A router behind another router sees a default route advertised on its LAN;
# that is not its uplink, and treating it as one would skip recovery forever.
printf 'default via fe80::2 dev br-lan proto ra\n' > "$STATE/default.route6"
out=$(sh "$PKG/status.sh")
case "$out" in
	*'"wan":0'*) ok 'a default route on the LAN bridge is not an uplink' ;;
	*) not_ok "the LAN advertisement counted as an uplink: $out" ;;
esac
printf 'default via fe80::1 dev eth1 proto ra\n' > "$STATE/default.route6"
out=$(sh "$PKG/status.sh")
case "$out" in
	*'"wan":1'*) ok 'an IPv6-only uplink is one' ;;
	*) not_ok "an IPv6 uplink was missed: $out" ;;
esac

# ---------------------------------------------------------------------------
printf '# status: demoted interface is reported\n'
reset_all
uci_set awgsplit.rules.via awg0
: > "$STATE/dead.awg0"
out=$(sh "$PKG/status.sh")
case "$out" in
	*'"dead":"awg0"'*) ok 'status names the demoted interface' ;;
	*) not_ok "status did not report it: $out" ;;
esac

# ---------------------------------------------------------------------------
printf '# status: the numbers the page shows for each tunnel\n'
reset_all
uci_set awgsplit.rules.via awg0
uci_set awgsplit.dns_awg0.server 10.99.0.1
echo 1 > "$STATE/ping.awg0"
run_round
check 'a round that moves the policy stamps the time' \
	"$(cat "$STATE/last_switch" 2>/dev/null)" 1000
check 'the round keeps the round-trip time' \
	"$(cat "$STATE/rtt.awg0" 2>/dev/null)" 4.3
echo 3 > "$STATE/restarts.awg0"
: > "$STATE/manual.awg1"
out=$(sh "$PKG/status.sh")
case "$out" in
	*'"last_switch":1000'*) ok 'status reports when the policy last moved' ;;
	*) not_ok "status did not report the time: $out" ;;
esac
case "$out" in
	*'"rtt":"awg0=4.3"'*) ok 'status reports the round-trip time' ;;
	*) not_ok "status did not report the rtt: $out" ;;
esac
case "$out" in
	*'"restarts":"awg0=3"'*) ok 'status reports the restarts' ;;
	*) not_ok "status did not report the restarts: $out" ;;
esac
case "$out" in
	*'"manual":"awg1"'*) ok 'status names the tunnel the user switched off' ;;
	*) not_ok "status did not name it: $out" ;;
esac
# A failed probe clears the number: an old value under a dead row would be a
# lie the page cannot tell apart from a current one.
rm -f "$STATE/ping.awg0"
run_round
check 'a failed probe clears the round-trip time' \
	"$(cat "$STATE/rtt.awg0" 2>/dev/null)" 0
out=$(sh "$PKG/status.sh")
case "$out" in
	*'"rtt":""'*) ok 'and status stops reporting it' ;;
	*) not_ok "status still reports it: $out" ;;
esac

# ---------------------------------------------------------------------------
printf '# endpoint names resolve through the WAN, never through the tunnel\n'
reset_all
uci_set awgsplit.dns.server 10.99.0.1
# What dnsmasq (pointed at the tunnel) would say, and what the WAN says.
printf 'Server:\t\t127.0.0.1\nAddress:\t127.0.0.1:53\n\nName:\tvpn.test\nAddress:\t9.9.9.9\n' \
	> "$STATE/resolve.vpn.test"
printf 'Server:\t\t1.1.1.1\nAddress:\t1.1.1.1:53\n\nName:\tvpn.test\nAddress:\t2.2.2.2\n' \
	> "$STATE/resolve.vpn.test@1.1.1.1"
check 'endpoint name is resolved by the WAN resolver' \
	"$( . "$TMP/lib/common.sh"; resolve_host vpn.test )" 2.2.2.2

printf 'nameserver 10.99.0.1\nnameserver 1.1.1.1\n' > "$TMP/resolv.auto"
check 'a tunnel resolver is never used as upstream' \
	"$( . "$TMP/lib/common.sh"; upstream_resolvers | tr '\n' ' ' )" '1.1.1.1 '

rm -f "$STATE/resolve.vpn.test@1.1.1.1"
# A resolver that answers "no such name" is not an answer.
printf 'Server:\t\t1.1.1.1\nAddress:\t1.1.1.1:53\n\n** server can.t find vpn.test: NXDOMAIN\n' \
	> "$STATE/resolve.vpn.test@1.1.1.1"
check 'a failed lookup is not mistaken for an address' \
	"$( . "$TMP/lib/common.sh"; resolve_host vpn.test || echo failed )" failed

rm -f "$STATE/resolve.vpn.test@1.1.1.1" "$STATE/resolve.vpn.test"
check 'no upstream answer means the tunnel is left alone' \
	"$( . "$TMP/lib/common.sh"; resolve_host vpn.test || echo failed )" failed

# ---------------------------------------------------------------------------
printf '# dns.sh keeps endpoint names on the WAN while lookups are tunnelled\n'
reset_all
uci_set awgsplit.main.dns_tunnel 1
uci_set awgsplit.dns_awg0.server 10.99.0.1
uci_set network.awg0peer.endpoint_host vpn.test
echo '10.99.0.1 dev awg0' > "$STATE/route.10.99.0.1"
sh "$PKG/dns.sh" --apply >/dev/null 2>&1
check 'lookups are tunnelled' "$(uci_get 'dhcp.@dnsmasq[0].noresolv')" 1
case " $(uci_get 'dhcp.@dnsmasq[0].server') " in
	*' /vpn.test/1.1.1.1 '*) ok 'the endpoint name has a WAN forwarder' ;;
	*) not_ok "no forwarder: $(uci_get 'dhcp.@dnsmasq[0].server')" ;;
esac
check 'the forwarder is stored without the dnsmasq keyword' \
	"$(uci_get awgsplit.dns.epserver)" '/vpn.test/1.1.1.1 /vpn.test/8.8.8.8'

sh "$PKG/dns.sh" --apply >/dev/null 2>&1
check 'a second apply does not duplicate the forwarder' \
	"$(uci_get awgsplit.dns.epserver)" '/vpn.test/1.1.1.1 /vpn.test/8.8.8.8'

uci_set network.awg0peer.endpoint_host vpn2.test
sh "$PKG/dns.sh" --apply >/dev/null 2>&1
check 'a renamed endpoint replaces the forwarder' \
	"$(uci_get awgsplit.dns.epserver)" '/vpn2.test/1.1.1.1 /vpn2.test/8.8.8.8'
case " $(uci_get 'dhcp.@dnsmasq[0].server') " in
	*'/vpn.test/'*) not_ok 'the old endpoint forwarder is still there' ;;
	*) ok 'the old endpoint forwarder is gone' ;;
esac

# A connection added to a tunnelled setup must be resolvable before its first
# ifup, so add.sh calls this on its own.
uci_set network.awg1peer.endpoint_host vpn3.test
sh "$PKG/dns.sh" --sync-endpoints >/dev/null 2>&1
case " $(uci_get awgsplit.dns.epserver) " in
	*' /vpn3.test/1.1.1.1 '*) ok 'a new connection gets its forwarder before ifup' ;;
	*) not_ok "missing: $(uci_get awgsplit.dns.epserver)" ;;
esac

uci_set awgsplit.main.dns_tunnel 0
sh "$PKG/dns.sh" --apply >/dev/null 2>&1
sh "$PKG/dns.sh" --sync-endpoints >/dev/null 2>&1
check 'nothing is forwarded once the resolver is back on the WAN' \
	"$(uci_get awgsplit.dns.epserver)" ''

# ---------------------------------------------------------------------------
printf '# no fallback: only the endpoint names resolve\n'
reset_all
uci_set awgsplit.rules.via awg0
uci_set awgsplit.dns_awg0.server 10.99.0.1
sh "$PKG/dns.sh" --apply >/dev/null 2>&1
check 'a connection with a DNS line keeps lookups in its tunnel' \
	"$(uci_get awgsplit.dns.iface)" awg0
check 'that is not the blocked state' "$(uci_get awgsplit.dns.blocked)" ''

# Same router, but the connection carries no DNS line: nothing can answer.
reset_all
uci_set awgsplit.rules.via awg0
uci_set network.awg0peer.endpoint_host vpn.test
sh "$PKG/dns.sh" --apply >/dev/null 2>&1
check 'lookups are refused, not sent to the internet' \
	"$(uci_get awgsplit.dns.blocked)" 1
check 'the resolver has no default server' \
	"$(uci_get 'dhcp.@dnsmasq[0].server')" '/vpn.test/1.1.1.1 /vpn.test/8.8.8.8'
check 'dnsmasq cannot pick one up from the lease' \
	"$(uci_get 'dhcp.@dnsmasq[0].noresolv')" 1
check 'the endpoint of the connection still reaches the WAN' \
	"$(uci_get awgsplit.dns.epserver)" '/vpn.test/1.1.1.1 /vpn.test/8.8.8.8'

out=$(sh "$PKG/status.sh")
case "$out" in
	*'"dns_blocked":1'*) ok 'status reports the refusal' ;;
	*) not_ok "status did not report it: $out" ;;
esac
case "$out" in
	*'"dns":0'*) ok 'status does not claim lookups are tunnelled' ;;
	*) not_ok "status claimed lookups are tunnelled: $out" ;;
esac

sh "$PKG/dns.sh" --apply >/dev/null 2>&1
check 'a second apply keeps the blocked state as it is' \
	"$(uci_get awgsplit.dns.epserver)" '/vpn.test/1.1.1.1 /vpn.test/8.8.8.8'

# The watchdog converges the forwarders every round, so an endpoint edited
# somewhere else does not leave a stale forwarder pointing at the WAN. The set
# itself is dns.sh's own responsibility (covered above); here it only matters
# that the round asks for it.
: > "$STATE/dns.log"
run_round
check 'the watchdog asks for a forwarder sync every round' \
	"$(grep -c '^dns --sync-endpoints' "$STATE/dns.log")" 1

sh "$PKG/dns.sh" --set-fallback 1 >/dev/null 2>&1
check 'the fallback switch is recorded' "$(uci_get awgsplit.main.dns_fallback)" 1
check 'with the fallback on the block is lifted' "$(uci_get awgsplit.dns.blocked)" ''
check 'and the resolver is back on the WAN' \
	"$(uci_get 'dhcp.@dnsmasq[0].noresolv')" ''

# A recorded "noresolv=1" that would leave dnsmasq without any server is our own
# footprint, not the user's setting: restoring it would leave a router that
# answers nothing. The lease resolvers come back instead.
reset_all
uci_set awgsplit.rules.via awg0
uci_set awgsplit.dns dns
uci_set awgsplit.dns.prev_noresolv 1
uci_set 'dhcp.@dnsmasq[0].noresolv' 1
sh "$PKG/dns.sh" --set 0 >/dev/null 2>&1
check 'a self-inflicted noresolv is not restored' \
	"$(uci_get 'dhcp.@dnsmasq[0].noresolv')" ''
check 'and the resolver is usable again' \
	"$(uci_get 'dhcp.@dnsmasq[0].server')" ''

# A router with no connections at all has nothing to protect.
reset_all
uci_set awgsplit.main.dns_tunnel 1
"$TMP/bin/uci" delete awgsplit.rules.via
sh "$PKG/dns.sh" --apply >/dev/null 2>&1
check 'no connections: nothing is blocked' "$(uci_get awgsplit.dns.blocked)" ''
check 'no connections: no server was installed' \
	"$(uci_get 'dhcp.@dnsmasq[0].server')" ''

uci_set awgsplit.main.dns_tunnel 0
sh "$PKG/dns.sh" --apply >/dev/null 2>&1
case " $(uci_get 'dhcp.@dnsmasq[0].server') " in
	*'/vpn.test/'*) not_ok 'the forwarder is still there after switching off' ;;
	*) ok 'switching the tunnel DNS off removes the forwarder' ;;
esac

# ---------------------------------------------------------------------------
printf '# diag: the diagnosis reads the peer section and the WAN resolver\n'
reset_all
uci_set awgsplit.dns.server 10.99.0.1
# A peer section that does not follow the <iface>peer convention: the helper
# must find it the same way the other scripts do.
"$TMP/bin/uci" delete network.awg0peer
uci_set network.awg0server amneziawg_awg0
uci_set network.awg0server.endpoint_host vpn.test
uci_set network.awg0server.endpoint_port 51820
printf 'Server:\t\t1.1.1.1\nAddress:\t1.1.1.1:53\n\nName:\tvpn.test\nAddress:\t2.2.2.2\n' \
	> "$STATE/resolve.vpn.test@1.1.1.1"

out=$(sh "$PKG/diag.sh" awg0)
check 'a fresh handshake is reported as ok' \
	"$(printf '%s\n' "$out" | sed -n 's/^code=//p')" ok
check 'the peer section is found by name, not by convention' \
	"$(printf '%s\n' "$out" | sed -n 's/^endpoint_host=//p')" vpn.test
check 'the endpoint name is resolved through the WAN' \
	"$(printf '%s\n' "$out" | sed -n 's/^resolved=//p')" 2.2.2.2

: > "$STATE/hs.awg0"
echo 1500 > "$STATE/tx.awg0"
out=$(sh "$PKG/diag.sh" awg0)
check 'traffic out and nothing back is reported as such' \
	"$(printf '%s\n' "$out" | sed -n 's/^code=//p')" no-reply

rm -f "$STATE/resolve.vpn.test@1.1.1.1"
out=$(sh "$PKG/diag.sh" awg0)
check 'a name that does not resolve is reported as such' \
	"$(printf '%s\n' "$out" | sed -n 's/^code=//p')" no-endpoint

reset_all
echo false > "$STATE/up.awg0"
out=$(sh "$PKG/diag.sh" awg0)
check 'an interface that never came up is reported as such' \
	"$(printf '%s\n' "$out" | sed -n 's/^code=//p')" iface-down

printf 'amneziawg: invalid key\n' > "$STATE/logread"
out=$(sh "$PKG/diag.sh" awg0)
check 'a rejected setting is reported as such' \
	"$(printf '%s\n' "$out" | sed -n 's/^code=//p')" bad-config

out=$(sh "$PKG/diag.sh" awg9)
check 'a connection that does not exist is reported as such' \
	"$(printf '%s\n' "$out" | sed -n 's/^code=//p')" no-iface

# ---------------------------------------------------------------------------
printf '# link.sh: manual disconnect marker\n'
reset_all
link_rc --name awg0 --down >/dev/null
check_file "$STATE/manual.awg0" 'disconnect writes the marker'
check 'disconnect takes the interface down' "$(grep -c '^ifdown awg0$' "$STATE/link.log")" 1
link_rc --name awg0 --up >/dev/null
check_no_file "$STATE/manual.awg0" 'connect clears the marker'
check 'connect brings the interface up' "$(grep -c '^ifup awg0$' "$STATE/link.log")" 1

# ---------------------------------------------------------------------------
printf '# dnsmasq: a restart that leaves it dead is rolled back\n'
# The failure this covers: noresolv=1 plus a server list dnsmasq will not start
# with. The page returns, the resolver is down, and every client on the LAN
# loses name resolution until someone opens a shell.
reset_all
uci_set awgsplit.main.dns_tunnel 0
uci_set awgsplit.dns_awg0.server 10.99.0.1
echo '10.99.0.1 dev awg0' > "$STATE/route.10.99.0.1"
echo 1 > "$STATE/break-dnsmasq"
sh "$PKG/dns.sh" --set 1 >/dev/null 2>&1
check 'a resolver change that kills dnsmasq exits non-zero' "$?" 1
check 'the tunnel resolver is not installed' "$(uci_get awgsplit.dns)" ''
check 'the lease resolvers are back' "$(uci_get 'dhcp.@dnsmasq[0].noresolv')" ''
check 'and no tunnel server is left in the list' \
	"$(uci_get 'dhcp.@dnsmasq[0].server')" ''
check 'and the switch is back where it was, not on' \
	"$(uci_get awgsplit.main.dns_tunnel)" 0

# The endpoint forwarders are the other way a dnsmasq rule this app wrote can
# keep the daemon from starting; the set that worked has to come back.
reset_all
uci_set awgsplit.main.dns_tunnel 1
uci_set awgsplit.dns_awg0.server 10.99.0.1
uci_set network.awg0peer.endpoint_host vpn.test
echo '10.99.0.1 dev awg0' > "$STATE/route.10.99.0.1"
sh "$PKG/dns.sh" --apply >/dev/null 2>&1
check 'the first forwarder is installed' "$(uci_get awgsplit.dns.epserver)" \
	'/vpn.test/1.1.1.1 /vpn.test/8.8.8.8'
echo 1 > "$STATE/break-dnsmasq"
uci_set network.awg0peer.endpoint_host vpn2.test
sh "$PKG/dns.sh" --sync-endpoints >/dev/null 2>&1
check 'a refused forwarder is not kept' "$(uci_get awgsplit.dns.epserver)" \
	'/vpn.test/1.1.1.1 /vpn.test/8.8.8.8'
case " $(uci_get 'dhcp.@dnsmasq[0].server') " in
	*'/vpn2.test/'*) not_ok 'the refused forwarder is still in dnsmasq' ;;
	*) ok 'the refused forwarder is out of dnsmasq' ;;
esac
check 'the refusal is logged' \
	"$(grep -c 'dnsmasq refused the endpoint forwarder' "$STATE/log")" 1

# ---------------------------------------------------------------------------
printf '# add.sh: nothing the page did not produce reaches UCI\n'
K='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
add_rc() { sh "$PKG/add.sh" "$@"; }
add_fails() {
	desc=$1
	shift
	out=$(add_rc "$@" 2>&1)
	rc=$?
	if [ "$rc" = 2 ]; then
		ok "$desc"
	else
		not_ok "$desc: rc=$rc, said '$out'"
	fi
}
reset_all
add_fails 'a name that is not an interface name is refused' \
	--name 'awg0 x' --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.1 --endpoint-port 51820
add_fails 'a shell metacharacter in the name is refused' \
	--name 'awg0;reboot' --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.1 --endpoint-port 51820
add_fails 'a port above 65535 is refused' \
	--name awg2 --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.1 --endpoint-port 70000
add_fails 'a port that is not a number is refused' \
	--name awg2 --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.1 --endpoint-port 1234x
add_fails 'a truncated key is refused' \
	--name awg2 --private-key AAAA --peer-key "$K" \
	--endpoint-host 10.0.0.1 --endpoint-port 51820
add_fails 'a host with a slash (a dnsmasq rule in the making) is refused' \
	--name awg2 --private-key "$K" --peer-key "$K" \
	--endpoint-host 'vpn.test/evil' --endpoint-port 51820
add_fails 'an address that is not one is refused' \
	--name awg2 --private-key "$K" --address not-an-address --peer-key "$K" \
	--endpoint-host 10.0.0.1 --endpoint-port 51820
add_fails 'two addresses on one line are refused' \
	--name awg2 --private-key "$K" --address '10.0.0.2/32 10.0.0.3/32' \
	--peer-key "$K" --endpoint-host 10.0.0.1 --endpoint-port 51820
add_fails 'an obfuscation option that is not one is refused' \
	--name awg2 --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.1 --endpoint-port 51820 --awg 'network.other=1'
check 'a refused call writes nothing' "$(uci_get network.awg2)" ''

add_rc --name awg2 --private-key "$K" --address 10.9.0.2/32 --peer-key "$K" \
	--endpoint-host vpn.test --endpoint-port 51821 --allowed-ip 0.0.0.0/0 \
	--keepalive 25 --awg awg_jc=4 >/dev/null
check 'a valid call creates the interface' "$(uci_get network.awg2.proto)" amneziawg
check 'with its address' "$(uci_get network.awg2.addresses)" 10.9.0.2/32
check 'and its peer' "$(uci_get network.awg2peer.endpoint_port)" 51821
check 'and the keepalive' "$(uci_get network.awg2peer.persistent_keepalive)" 25
check 'and the obfuscation option' "$(uci_get network.awg2.awg_jc)" 4
check 'and it is marked to come up at boot' "$(uci_get network.awg2.auto)" 1
check 'and it does not take the default route' \
	"$(uci_get network.awg2peer.route_allowed_ips)" 0

# An omitted port still means the WireGuard default.
add_rc --name awg3 --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.9 >/dev/null
check 'an omitted port defaults to 51820' \
	"$(uci_get network.awg3peer.endpoint_port)" 51820

# The name the client gave the server is a display name; the interface keeps
# the awgN name pbr and the watchdog point at.
add_rc --name awg4 --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.10 --label 'Amsterdam NL' >/dev/null
check 'the client name becomes the display name' \
	"$(uci_get network.awg4.description)" 'Amsterdam NL'
check 'and the interface is still named by its awgN name' \
	"$(uci_get network.awg4.proto)" amneziawg
add_rc --name awg5 --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.11 --label '阿姆斯特丹' >/dev/null
check 'a name in another script is kept as it is' \
	"$(uci_get network.awg5.description)" '阿姆斯特丹'
add_rc --name awg6 --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.12 >/dev/null
check 'a paste without a name leaves the display name unset' \
	"$(uci_get network.awg6.description)" ''
add_fails 'a display name with a newline is refused' \
	--name awg7 --private-key "$K" --peer-key "$K" \
	--endpoint-host 10.0.0.13 --label 'two
lines'
check 'and that refused call wrote nothing' "$(uci_get network.awg7)" ''

# ---------------------------------------------------------------------------
printf '# apply.sh: a policy names a connection that exists\n'
reset_all
out=$(sh "$PKG/apply.sh" --iface awg9 --mode global 2>&1)
check 'an unknown connection is refused' "$?" 2
case "$out" in
	*'no such connection'*) ok 'and the message says so' ;;
	*) not_ok "unexpected message: $out" ;;
esac
sh "$PKG/apply.sh" --iface awg0 --mode bogus >/dev/null 2>&1
check 'an unknown mode is refused' "$?" 2
out=$(sh "$PKG/apply.sh" --iface awg0 --mode split --v4 'not a prefix' 2>&1)
check 'a destination that is not a prefix is refused' "$?" 2

sh "$PKG/apply.sh" --iface awg0 --mode split --v4 '1.2.3.0/24' --v6 '2001:db8::/32' >/dev/null
check 'the pasted list becomes the policy' \
	"$(uci_get pbr.awgsplit_main.dest_addr)" '1.2.3.0/24 2001:db8::/32'
check 'and is kept in awgsplit' "$(uci_get awgsplit.rules.dest)" 1.2.3.0/24
check 'and the policy names the connection' "$(uci_get pbr.awgsplit_main.interface)" awg0

# The device side. An empty list is pbr's "any source", which is what the page
# shows as the default; a non-empty one is the household's "only the TV".
sh "$PKG/apply.sh" --iface awg0 --mode split --v4 '1.2.3.0/24' \
	--src "$(printf '192.168.1.50\n192.168.1.0/24')" --src6 '2001:db8:1::/64' \
	>/dev/null
check 'the device list becomes the source side of the policy' \
	"$(uci_get pbr.awgsplit_main.src_addr)" \
	'192.168.1.50 192.168.1.0/24 2001:db8:1::/64'
check 'and is kept in awgsplit' "$(uci_get awgsplit.rules.src)" \
	'192.168.1.50 192.168.1.0/24'
check 'and its IPv6 half too' "$(uci_get awgsplit.rules.src6)" '2001:db8:1::/64'
check 'a source list turns IPv6 on in pbr' \
	"$(uci_get pbr.config.ipv6_enabled)" 1
out=$(sh "$PKG/apply.sh" --iface awg0 --mode split --v4 '1.2.3.0/24' \
	--src 'not-a-device' 2>&1)
check 'a device list entry that is not an address is refused' "$?" 2
sh "$PKG/apply.sh" --iface awg0 --mode split --v4 '1.2.3.0/24' >/dev/null
check 'an apply without a device list covers every device again' \
	"$(uci_get pbr.awgsplit_main.src_addr)" ''
check 'and the kept list is cleared with it' \
	"$(uci_get awgsplit.rules.src)" ''

# The IPv6 guard: one fw4 rule, only while a v4-only split list is in force and
# fail-open has not asked for the WAN instead.
printf '# apply: the IPv6 guard is one firewall rule\n'
reset_all
sh "$PKG/apply.sh" --iface awg0 --mode split --v4 '1.2.3.0/24' --block-v6 1 >/dev/null
check 'the IPv6 guard is a firewall rule' \
	"$(uci_get firewall.awgsplit_v6.family)" ipv6
check 'and rejects LAN IPv6 to the WAN' \
	"$(uci_get firewall.awgsplit_v6.target)" REJECT
check 'for every protocol, not just TCP and UDP' \
	"$(uci_get firewall.awgsplit_v6.proto)" all
sh "$PKG/apply.sh" --iface awg0 --mode split --v4 '1.2.3.0/24' \
	--v6 '2001:db8::/32' --block-v6 1 >/dev/null
check 'an IPv6 destination removes the guard' \
	"$(uci_get firewall.awgsplit_v6)" ''
reset_all
uci_set awgsplit.main.fail_open 1
sh "$PKG/apply.sh" --iface awg0 --mode split --v4 '1.2.3.0/24' --block-v6 1 >/dev/null
check 'fail-open does not install the guard' \
	"$(uci_get firewall.awgsplit_v6)" ''

# Names for the split list. The page offers this so "resolve it and paste the
# address" is one click, through the WAN resolvers the watchdog also uses.
printf '# resolve.sh: names in the list become addresses\n'
reset_all
printf 'Server:\t\t1.1.1.1\nAddress:\t1.1.1.1:53\n\nName:\texample.test\nAddress:\t93.184.216.34\n' \
	> "$STATE/resolve.example.test@1.1.1.1"
check 'a name is looked up through the WAN' \
	"$(sh "$PKG/resolve.sh" example.test)" 'ok example.test 93.184.216.34'
check 'a name the WAN cannot answer says so' \
	"$(sh "$PKG/resolve.sh" nowhere.test)" 'fail nowhere.test no-answer'
check 'a token that is not a name is refused, not passed on' \
	"$(sh "$PKG/resolve.sh" '-x')" 'fail -x invalid-name'
check 'and so is a name with a space in it' \
	"$(sh "$PKG/resolve.sh" 'a b')" 'fail a b invalid-name'
out=$(sh "$PKG/resolve.sh" example.test nowhere.test)
check 'one line per name, ok and fail together' "$(printf '%s\n' "$out" | wc -l)" 2

# A dual-stack name answers with an A and an AAAA record; keeping only one of
# them routes half of that server's traffic around the tunnel.
printf 'Name:\tdual.test\nAddress 1: 93.184.216.34\nAddress 2: 2606:2800:220:1::1\n' \
	> "$STATE/resolve.dual.test@1.1.1.1"
check 'a dual-stack name yields both addresses' \
	"$(sh "$PKG/resolve.sh" dual.test | tr '\n' '|')" \
	'ok dual.test 93.184.216.34|ok dual.test 2606:2800:220:1::1|'

printf '\n'
if [ "$FAILED" = 0 ]; then
	echo 'all tests passed'
else
	echo 'FAILURES'
fi
exit "$FAILED"
