#!/bin/sh
# Turn names into addresses for the split list.
#
# The page refuses a domain in that list on purpose - the routing decision is
# an nft match on the destination address - but "resolve it and paste the
# address instead" is advice a user cannot follow from a phone. This helper
# does exactly that one thing: it asks the WAN resolvers the same way the
# watchdog resolves an endpoint name, and prints one machine-readable line per
# name so the page can rewrite the list.
#
# Usage: resolve.sh NAME...
# Output: "ok <name> <address>" or "fail <name> <reason>"
set -u

LIB=${AWGSPLIT_DIR:-/usr/libexec/awg-split}
# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. "$LIB/common.sh"

[ $# -gt 0 ] || { echo 'usage: resolve.sh NAME...' >&2; exit 2; }

for name in "$@"; do
	# Anything that is not a plain host name is refused rather than handed to
	# a resolver: a leading dash would be read as an option, and a name with
	# a space is two names.
	case "$name" in
		''|-*|*[!A-Za-z0-9._-]*) echo "fail $name invalid-name"; continue ;;
	esac
	addr=$(resolve_host "$name" 2>/dev/null || true)
	if [ -n "$addr" ]; then
		echo "ok $name $addr"
	else
		echo "fail $name no-answer"
	fi
done
