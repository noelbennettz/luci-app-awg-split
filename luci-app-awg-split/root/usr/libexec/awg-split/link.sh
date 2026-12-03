#!/bin/sh
# Bring one tunnel up or down from the page.
#
# The watchdog now restarts tunnels that stop working, so a plain ifdown would
# be undone on the next round. A manual disconnect leaves a marker in tmpfs;
# recovery skips that interface until Connect clears it. A reboot forgets the
# marker, which matches the old promise that Disconnect is temporary because
# network.<name>.auto is not touched.
#
# Usage: link.sh --name awg0 --up|--down
set -e

LIB=${AWGSPLIT_DIR:-/usr/libexec/awg-split}
# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. "$LIB/common.sh"

NAME=; ACTION=
while [ $# -gt 0 ]; do
	case "$1" in
		--name) NAME=$2; shift 2 ;;
		--up)   ACTION=up; shift ;;
		--down) ACTION=down; shift ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

[ -n "$NAME" ] || { echo "missing --name" >&2; exit 2; }
[ -n "$ACTION" ] || { echo "missing --up or --down" >&2; exit 2; }
uci -q get "network.$NAME" >/dev/null 2>&1 || { echo "no such interface: $NAME" >&2; exit 2; }

case "$ACTION" in
	down)
		manual_mark "$NAME"
		ifdown "$NAME" >/dev/null 2>&1 || true
		;;
	up)
		manual_clear "$NAME"
		state_set_num "attempts.$NAME" 0
		state_set_num "next.$NAME" 0
		state_set_num "probe_fail.$NAME" 0
		rm -f "$(state_file "dead.$NAME")" 2>/dev/null || true
		ifup "$NAME" >/dev/null 2>&1 || true
		;;
esac

echo "ok $NAME $ACTION"
