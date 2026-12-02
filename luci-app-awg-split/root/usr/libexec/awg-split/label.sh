#!/bin/sh
# Set the display name of a tunnel.
#
# The netdev's own name (awg0, awg1) is what UCI, pbr and the watchdog refer to;
# renaming it would mean rewriting all of those and could break a policy that is
# in use. The standard interface description is display-only, so a label there
# gives a user "Work" or "Home" on the row without touching anything that routes.
#
# Usage: label.sh --name awg0 --label "Work"
#        label.sh --name awg0 --label ""      (drop the label)
set -e

NAME=''
LABEL=''

while [ $# -gt 0 ]; do
	case "$1" in
		--name)  NAME=$2; shift 2 ;;
		--label) LABEL=$2; shift 2 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

[ -n "$NAME" ] || { echo "missing --name" >&2; exit 2; }
uci -q get "network.$NAME" >/dev/null 2>&1 || {
	echo "no such interface: $NAME" >&2
	exit 2
}

case "$LABEL" in
	*'
'*) echo "the label may not contain a newline" >&2; exit 2 ;;
esac

if [ -n "$LABEL" ]; then
	uci set "network.$NAME.description=$LABEL"
else
	uci -q delete "network.$NAME.description" 2>/dev/null || true
fi
uci commit network
echo "ok $NAME"
