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
# Output: {"running":0|1,"rules":N,"applied":0|1}
set -u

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

printf '{"running":%d,"rules":%d,"applied":%d}\n' "$running" "$rules" "$applied"
