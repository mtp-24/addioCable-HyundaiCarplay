#!/bin/sh
# om_popup.sh "<title>" "<text>" [ms] - an on-screen system pop-up from a root script.
# Port of ioniq5-mods/owner-menu/om_popup.sh: NotificationManager on the session D-Bus,
# NotifySystemPopupRequest(int32 250, ay payload). Payload: ten little-endian u32
# (1, 1, 0, 1028, <ms>, <title bytes>, <text bytes>, 1, 0, 0), then the title, then the text.
# The layout comes from the Ioniq 6/5 units; on 260319 it must be checked once with dbus-monitor
# (PORT-260319.md). Fix: ms is digits only (it reaches shell arithmetic), clamped 1000..30000;
# the session bus address is parsed, not sourced; the log is bounded.
set -u
. "$(dirname "$0")/om_lib.sh"
LOG=$MLOG/popup.log
T=$(printf %s "${1:-Owner menu}" | tr -d '\000-\010\013-\037' | cut -c1-100)
B=$(printf %s "${2:-}" | tr -d '\000-\010\013-\037' | cut -c1-380)
MS=${3:-6000}
case "$MS" in ''|*[!0-9]*) MS=6000 ;; esac
[ ${#MS} -le 5 ] || MS=30000
[ "$MS" -lt 1000 ] && MS=1000; [ "$MS" -gt 30000 ] && MS=30000
WAIT=${OM_POPUP_WAIT:-20}
case "$WAIT" in ''|*[!0-9]*) WAIT=20 ;; esac

le(){ echo "$(($1 & 255)),$(($1 >> 8 & 255)),$(($1 >> 16 & 255)),$(($1 >> 24 & 255))"; }
bytes(){ printf %s "$1" | od -An -v -tu1 | tr -s ' \n' ',' | sed 's/^,//; s/,$//'; }

DBUS_SESSION_BUS_ADDRESS=$(session_bus); export DBUS_SESSION_BUS_ADDRESS
tl=$(printf %s "$T" | wc -c); bl=$(printf %s "$B" | wc -c)
p="$(le 1),$(le 1),$(le 0),$(le 1028),$(le "$MS"),$(le $((tl + 0))),$(le $((bl + 0))),$(le 1),$(le 0),$(le 0)"
tb=$(bytes "$T"); bb=$(bytes "$B")
[ -n "$tb" ] && p="$p,$tb"; [ -n "$bb" ] && p="$p,$bb"

i=0; r=""
while :; do
  r=$(dbus-send --session --print-reply --reply-timeout=3000 --dest=com.lge.hkmc.avn.appfunc.NotificationManager \
      /com/lge/hkmc/avn/appfunc/notification com.lge.hkmc.avn.appfunc.appInterface.NotifySystemPopupRequest \
      int32:250 "array:byte:$p" 2>&1) && { mlog "$LOG" "shown: '$T' / '$B' (${MS} ms)"; exit 0; }
  i=$((i + 1)); [ $i -ge "$WAIT" ] && break; sleep 1
done
mlog "$LOG" "FAILED after $i tries: '$T': $(echo "$r" | tail -n 1 | cut -c1-200)"
exit 1
