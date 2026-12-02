#!/bin/sh
# Is the routing engine actually running, and how many rules does it have?
#
# Address-only routing means there is no nft set to count: pbr turns the list
# into inline rules, so "is pbr up" plus "how many entries are configured" is the
# honest status.
#
# Output: {"running":0|1,"rules":N}
set -u

running=0
/etc/init.d/pbr status >/dev/null 2>&1 && running=1

v4=$(uci -q get awgsplit.rules.dest 2>/dev/null || true)
v6=$(uci -q get awgsplit.rules.dest6 2>/dev/null || true)
# A kept list with no policy (the tunnel that carried it was removed) is not
# active; counting it would claim rules that pbr does not have.
if ! uci -q get pbr.awgsplit_main >/dev/null 2>&1; then
	v4=''
	v6=''
fi
# shellcheck disable=SC2086  # word splitting is the point: count the entries
set -- $v4 $v6
rules=$#

printf '{"running":%d,"rules":%d}\n' "$running" "$rules"
