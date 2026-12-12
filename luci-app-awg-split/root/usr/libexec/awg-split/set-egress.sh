#!/bin/sh
# Change only the failover settings: the egress order and the fail-open choice.
#
# The destination list belongs to the split-routing page and must survive this,
# so this script touches awgsplit.main.fail_open and awgsplit.rules.via and
# nothing else. The watchdog is restarted so a new order takes effect at once.
#
# Usage: set-egress.sh --via "awg0 awg1" [--fail-open 0|1]
set -e

VIA=''
FAILOPEN=''

while [ $# -gt 0 ]; do
	case "$1" in
		--via)       VIA=$2; shift 2 ;;
		--fail-open) FAILOPEN=$2; shift 2 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

[ -n "$VIA" ] || { echo "missing --via" >&2; exit 2; }
[ -f /etc/config/awgsplit ] || touch /etc/config/awgsplit 2>/dev/null || true

if [ -n "$FAILOPEN" ]; then
	uci set awgsplit.main.fail_open="$FAILOPEN"
fi

uci -q delete awgsplit.rules.via 2>/dev/null || true
for i in $VIA; do
	uci add_list "awgsplit.rules.via=$i"
done

uci commit awgsplit
# The fail-open choice decides whether the next boot's guard may block; write
# the file it reads (or remove it) before the daemon is restarted.
/usr/libexec/awg-split/guard.sh --write >/dev/null 2>&1 || true
# Fail-open is part of this write and decides what traffic may do; name lookups
# answer to their own switch (awgsplit.main.dns_fallback). Converge the resolver
# now instead of waiting for the next watchdog round, which stays quiet while
# nothing is healthy because the chosen connection did not change.
/usr/libexec/awg-split/dns.sh --apply >/dev/null 2>&1 || true
/etc/init.d/awgsplit restart >/dev/null 2>&1 || true
echo "ok $VIA"
