#!/bin/sh
# om_logs.sh list | export [<selection file>] | delete <selection file> | clear
# The Logs page's files (paths relative to /rw_data/om):
#   *.log                addioCable's own logs (iap2-bridge-*.log ...): listed and exported, never deleted here
#   menu/log/*.log       the menu's logs
#   menu/can/*.txt       CAN captures (om_canlog.sh)
# A selection file holds one relative path per line (from the menu, base64 over om_svc); each
# line must match the pattern below and name an existing file, else it is skipped.
set -u
. "$(dirname "$0")/om_lib.sh"
EL=$MLOG/export.log

rel_ok(){
  case "$1" in ''|*..*|*/./*) return 1 ;; esac
  printf '%s\n' "$1" | grep -qE '^([A-Za-z0-9][A-Za-z0-9._-]*\.log|menu/log/[A-Za-z0-9][A-Za-z0-9._-]*\.log|menu/can/[A-Za-z0-9][A-Za-z0-9._-]*\.txt)$' && [ -f "$OM/$1" ]
}
list(){
  ( cd "$OM" 2>/dev/null || exit 0
    for f in *.log menu/log/*.log menu/can/*.txt; do
      [ -f "$f" ] && echo "$f $(( $(wc -c 2>/dev/null < "$f" || echo 0) + 0 ))"
    done | sort )
}
can_current(){ [ "$(sh "$(dirname "$0")/om_canlog.sh" state 2>/dev/null)" = on ] && cat "$RUN/canlog.cur" 2>/dev/null; }

case "${1:-list}" in
  list) list ;;
  export)
    SEL=${2:-}
    : > "$EL"; mlog "$EL" "export start ${SEL:+(selected files)}"
    dest=""
    for m in $(usb_mounts); do
      mount -o remount,rw "$m" 2>/dev/null
      if ( : > "$m/.om_wtest" ) 2>/dev/null; then rm -f "$m/.om_wtest"; dest=$m; break; fi
      mlog "$EL" "USB not writable: $m"
    done
    [ -n "$dest" ] || { echo "no writable USB stick - insert a FAT/exFAT stick and Export again"; exit 0; }
    d="$dest/owner-logs-$(date +%Y%m%d-%H%M%S 2>/dev/null)"; mkdir -p "$d" 2>/dev/null
    if [ -n "$SEL" ]; then tr -d '\r' < "$SEL"; else list | cut -d' ' -f1; fi > "$RUN/export.list"
    n=0; bad=0; kb=0
    while read -r f; do
      [ -n "$f" ] || continue
      rel_ok "$f" || { mlog "$EL" "skipped: $(printf '%s' "$f" | cut -c1-80)"; bad=$((bad + 1)); continue; }
      case "$f" in */*) mkdir -p "$d/${f%/*}" 2>/dev/null ;; esac
      if cp "$OM/$f" "$d/$f" 2>>"$EL"; then n=$((n + 1)); kb=$((kb + $(wc -c < "$OM/$f") / 1024))
      else mlog "$EL" "copy FAILED: $f (stick full?)"; bad=$((bad + 1)); fi
    done < "$RUN/export.list"
    rm -f "$RUN/export.list" "$SEL" 2>/dev/null
    mlog "$EL" "copied $n files ($kb KB) to $d, $bad skipped/failed"
    cp "$EL" "$d/" 2>/dev/null; sync 2>/dev/null
    echo "exported $n file(s), $kb KB to USB (${d#"$dest"/})$([ $bad -gt 0 ] && echo ", $bad skipped")"
    ;;
  delete)
    SEL=${2:-}; [ -f "$SEL" ] || { echo "nothing to delete"; exit 0; }
    cur=$(can_current); n=0; kept=0
    while read -r f; do
      f=$(printf '%s' "$f" | tr -d '\r'); [ -n "$f" ] || continue
      case "$f" in menu/*) ;; *) kept=$((kept + 1)); continue ;; esac   # addioCable's logs stay
      rel_ok "$f" || { kept=$((kept + 1)); continue; }
      [ "$OM/$f" = "$cur" ] && { kept=$((kept + 1)); continue; }
      rm -f "$OM/$f" && n=$((n + 1))
    done < "$SEL"
    rm -f "$SEL"; sync 2>/dev/null
    mlog "$MLOG/om_svc.log" "deleted $n file(s) from the Logs page"
    echo "deleted $n file(s)$([ $kept -gt 0 ] && echo " ($kept kept: CarPlay logs, being written, or not allowed)")"
    ;;
  clear)
    cur=$(can_current); n=0
    for f in "$MLOG"/*.log "$MENU"/can/*.txt; do
      [ -f "$f" ] || continue
      [ "$f" = "$cur" ] && continue
      case "$f" in "$MLOG/om_svc.log"|"$MLOG/menu.log") : > "$f"; continue ;; esac
      rm -f "$f" && n=$((n + 1))
    done
    mlog "$MLOG/om_svc.log" "menu logs cleared ($n files)"
    echo "cleared $n menu log file(s) (addioCable's CarPlay logs are kept)"
    ;;
  *) echo "usage: om_logs.sh list|export [sel]|delete <sel>|clear"; exit 1 ;;
esac
exit 0
