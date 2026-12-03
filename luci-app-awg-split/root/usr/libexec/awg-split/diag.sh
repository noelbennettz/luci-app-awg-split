#!/bin/sh
# Collect the facts behind "it does not connect" and hand the UI a machine
# readable verdict. The wording lives in the browser on purpose: this script
# emits facts, the page turns them into a sentence a normal person can act on,
# and that sentence can be translated without touching shell code.
#
# Output: key=value lines
#   code=ok|no-iface|iface-down|bad-config|no-endpoint|no-send|no-reply|unknown
#   plus up/age/rx/tx/endpoint_host/endpoint_port/resolved/log (log is |-joined)
#
# diag.sh <interface>
set -u

LIB=${AWGSPLIT_DIR:-/usr/libexec/awg-split}
# shellcheck source=luci-app-awg-split/root/usr/libexec/awg-split/common.sh
. "$LIB/common.sh"

NAME=$1
[ -n "$NAME" ] || { echo "usage: diag.sh <interface>" >&2; exit 2; }

emit() { printf '%s=%s\n' "$1" "$2"; }

if ! awg show "$NAME" >/dev/null 2>&1; then
	emit code no-iface
	emit iface "$NAME"
	exit 0
fi

UP=$(ubus call "network.interface.$NAME" status 2>/dev/null \
	| jsonfilter -e '@.up' 2>/dev/null || true)
[ -n "$UP" ] || UP=false

HS=$(awg show "$NAME" latest-handshakes 2>/dev/null | awk 'NR==1 {print $2}')
RX=$(awg show "$NAME" transfer 2>/dev/null | awk 'NR==1 {print $2}')
TX=$(awg show "$NAME" transfer 2>/dev/null | awk 'NR==1 {print $3}')
HS=${HS:-0}
RX=${RX:-0}
TX=${TX:-0}
NOW=$(date +%s)
AGE=-1
if [ "$HS" -gt 0 ] 2>/dev/null; then
	AGE=$((NOW - HS))
fi

PEER=$(peer_section "$NAME" 2>/dev/null || true)
EPH=''; EPP=''
if [ -n "$PEER" ]; then
	EPH=$(uci -q get "network.$PEER.endpoint_host" 2>/dev/null || true)
	EPP=$(uci -q get "network.$PEER.endpoint_port" 2>/dev/null || true)
fi

# Ask the WAN, not the router's resolver: the endpoint name is allowed to leave
# the tunnel by design, and this is the one question the diagnostic answers.
RESOLVED=''
if [ -n "$EPH" ]; then
	if is_ip "$EPH"; then
		RESOLVED=$EPH
	else
		RESOLVED=$(resolve_host "$EPH" || true)
	fi
fi

# Only the lines that explain a failure; the tail keeps it short enough to read.
LOG=$(logread 2>/dev/null \
	| grep -iE "amneziawg|netifd.*${NAME}|${NAME}.*error" \
	| tail -6 \
	| sed 's/^/ /' \
	| tr '\n' '|' \
	| cut -c1-600)

emit iface "$NAME"
emit up "$UP"
emit age "$AGE"
emit rx "$RX"
emit tx "$TX"
emit endpoint_host "$EPH"
emit endpoint_port "$EPP"
emit resolved "$RESOLVED"
emit log "$LOG"

case "$UP" in
	true) ;;
	*)
		# A rejected key or a bad parameter is quoted by netifd in the log; if
		# there is one, that is the whole answer.
		if echo "$LOG" | grep -qiE 'not the correct|parsing|invalid|error'; then
			emit code bad-config
		else
			emit code iface-down
		fi
		exit 0
		;;
esac

if [ -z "$EPH" ]; then
	emit code bad-config
	exit 0
fi

if [ -z "$RESOLVED" ]; then
	emit code no-endpoint
	exit 0
fi

if [ "$AGE" -ge 0 ] && [ "$AGE" -lt 180 ]; then
	emit code ok
	exit 0
fi

if [ "$TX" -gt 0 ] && [ "$RX" -eq 0 ]; then
	emit code no-reply
	exit 0
fi

if [ "$TX" -eq 0 ]; then
	emit code no-send
	exit 0
fi

emit code unknown
