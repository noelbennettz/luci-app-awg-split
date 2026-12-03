#!/bin/sh
# "Connect when the router boots" for one tunnel.
#
# netifd treats a missing 'auto' as yes, so the switch has to write an explicit
# 0 to keep the tunnel down, and taking the interface down now is what makes the
# change visible: 'auto' only decides what happens at the next boot.
#
# Usage: boot.sh --name awg0 --on|--off
set -e

# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. /usr/libexec/awg-split/common.sh

NAME=; ON=
while [ $# -gt 0 ]; do
	case "$1" in
		--name) NAME=$2; shift 2 ;;
		--on)   ON=1; shift ;;
		--off)  ON=0; shift ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

[ -n "$NAME" ] || { echo "missing --name" >&2; exit 2; }
[ -n "$ON" ]   || { echo "missing --on or --off" >&2; exit 2; }
uci -q get "network.$NAME" >/dev/null 2>&1 || { echo "no such interface: $NAME" >&2; exit 2; }

uci set "network.$NAME.auto=$ON"
uci commit network

if [ "$ON" = 1 ]; then
	manual_clear "$NAME"
	state_set_num "attempts.$NAME" 0
	state_set_num "next.$NAME" 0
	state_set_num "probe_fail.$NAME" 0
	rm -f "$(state_file "dead.$NAME")" 2>/dev/null || true
	ifup "$NAME" >/dev/null 2>&1 || true
else
	# auto=0 takes it down now; the marker keeps the watchdog's recovery from
	# bringing it straight back up.
	manual_mark "$NAME"
	ifdown "$NAME" >/dev/null 2>&1 || true
fi
echo "ok $NAME auto=$ON"
