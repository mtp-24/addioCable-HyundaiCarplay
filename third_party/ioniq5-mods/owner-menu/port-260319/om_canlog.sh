#!/bin/sh
# om_canlog.sh on | off | state | mark <text> - CAN logging for the Owner menu (Kia Sportage 260319).
# LISTEN-ONLY: it reads the head unit's own DLT offline trace (/log_data/dltlog) with dlt-convert
# and writes text files; it never opens /dev/ttyS1, never sends a CAN frame or a micom command.
# Port of ioniq5-mods/owner-menu/om_canlog.sh. Fixes (owner-menu-port-notes.md M1/lows):
#   - the keeper's pid file lives in /run/om-menu (gone after a reboot) and is only acted on while
#     /proc/<pid>/cmdline is still "om_canlog.sh keeper"; a stale one is cleared at start
#   - the view file is bounded; the capture stops itself at 40 MB; the menu's log dir is used
# Columns of a capture line: time, type, id, data:
#   TX   0x<id> <8 data bytes>   frames the head unit sent (micommanager "WRITE Data ... aa 04 00 0b")
#   RX   0x<id> <data bytes>     frames the home app logged (QCANControllerListener::debugCANFrame)
#   SIG  <text>                  signals the home app decoded (onCAN_data_received*)
#   MCU< / MCU>                  raw micom traffic, undecoded; MARK <text>: menu actions
# Which of these the 260319 build logs at all is unverified (PORT-260319.md).
set -u
D0=$(dirname "$0")
. "$D0/om_lib.sh"
D=$MENU/can; VIEW=$MLOG/can-log.log; DLT=${OM_DLTDIR:-/log_data/dltlog}
PIDF=$RUN/canlog.pid; PAT="*om_canlog.sh keeper*"; CUR=$RUN/canlog.cur; IDX=$RUN/canlog.idx; MAXF=$RUN/canlog.max
CAP_BYTES=41943040
mkdir -p "$D" 2>/dev/null; label "$D"

running(){ pid_ok "$PIDF" "$PAT" >/dev/null; }
# /rw_data must keep room: no start with menu/can over 150 MB or under 200 MB free, and a running
# capture stops itself when free space drops under 200 MB
CAN_MAX_KB=153600; FREE_MIN_KB=204800
free_kb(){ df -Pk "$MENU" 2>/dev/null | awk 'NR > 1 && $(NF - 2) ~ /^[0-9]+$/ { a = $(NF - 2) } END { print a + 0 }'; }
can_kb(){ du -sk "$D" 2>/dev/null | awk '{ print $1 + 0; exit }'; }
size(){ echo $(( $(wc -c 2>/dev/null < "$1" || echo 0) + 0 )); }

# one pass: append every not-yet-seen CAN message of the trace files from the last one read onwards
pass(){
  set -- $(cat "$IDX" 2>/dev/null); lf=${1:-}; li=${2:--1}
  files=""; [ -n "$lf" ] && files=$(ls $DLT/*.dlt 2>/dev/null | L=$lf awk '{n = $0; sub(/.*\//, "", n); if (n >= ENVIRON["L"]) print}')
  [ -n "$files" ] || files=$(ls $DLT/*.dlt 2>/dev/null | tail -n 2)    # first pass, or the counter restarted
  for f in $files; do
    k=$(basename "$f"); last=-1; [ "$k" = "$lf" ] && last=$li
    case "$last" in ''|*[!0-9-]*) last=-1 ;; esac
    # only the messages after the last one seen are printed (-b, one message of overlap that the
    # index check below drops); dlt-convert still indexes the file, so a pass runs every 30 s
    B=""; [ "$last" -ge 0 ] && B="-b $last"
    dlt-convert -a $B "$f" 2>/dev/null | LAST=${last:--1} MAXF=$MAXF awk '
      function nz(h){ sub(/^0+/, "", h); return (h == "") ? "0" : h }
      function after(s, key){ i = index(s, key); return i ? substr(s, i + length(key)) : "" }
      BEGIN{ l = ENVIRON["LAST"] + 0; m = l }
      $1 ~ /^[0-9]+$/ && $2 ~ /^20[0-9][0-9]\// {
        if ($1 + 0 <= l) next
        if ($1 + 0 > m) m = $1 + 0
        t = $3
        if (index($0, "WRITE Data(")) {
          s = after(after($0, "WRITE Data("), ") "); sub(/\].*/, "", s); n = split(s, b, " ")
          if (n >= 15 && b[1] == "aa" && b[2] == "04" && b[4] == "0b") {
            d = b[8]; for (j = 9; j <= 15; j++) d = d " " b[j]
            print t "  TX   0x" nz(b[5] b[6]) "  " d
          } else print t "  MCU> " s
        } else if (index($0, "READ Data(")) {
          s = after(after($0, "READ Data("), ") "); sub(/\].*/, "", s); print t "  MCU< " s
        } else if (index($0, "debugCANFrame")) {
          s = after($0, "CAN ID: "); sub(/"\].*/, "", s)
          id = s; sub(/,.*/, "", id); dd = after(s, "Data: "); sub(/ +$/, "", dd)
          print t "  RX   " id "  " dd
        } else if (index($0, "onCAN_data_received")) {
          s = after(after(after($0, "onCAN_data_received"), "]["), "] "); sub(/\]$/, "", s)
          print t "  SIG  " s
        }
      }
      END{ print m > ENVIRON["MAXF"] }' >> "$CAP"
    echo "$k $(cat "$MAXF" 2>/dev/null)" > "$IDX"
  done
}

view(){   # the small file the Logs page opens (the full capture can be far too big for it)
  { echo "==== CAN logging (listen-only): $1 ===="
    echo "full file: menu/can/$(basename "$CAP"), $(wc -l 2>/dev/null < "$CAP") lines - Export -> USB"
    [ -n "${2:-}" ] && cat "$2"
    echo "---- last 60 TX / RX / SIG / MARK lines ----"
    grep -v -e ' MCU< ' -e ' MCU> ' "$CAP" 2>/dev/null | grep -v '^#' | tail -n 60
  } > "$VIEW.n" 2>/dev/null; mv -f "$VIEW.n" "$VIEW"
  label "$VIEW" "$CAP"
}
summary(){
  awk '$1 !~ /^[0-9][0-9]:/ { next } $2 == "TX" || $2 == "RX" { c[$2 "_" $3]++ } { n[$2]++ }
       END{ for (k in n) printf "  %-5s %d\n", k, n[k]
            for (k in c) printf "  %-14s %d\n", k, c[k] }' "$CAP" 2>/dev/null \
    | sort -k2 -n -r | head -n 40 > "$RUN/canlog.sum"
}
keeper(){
  CAP=$(cat "$CUR"); : > "$IDX"
  while :; do
    fk=$(free_kb)
    if [ "$fk" -lt $FREE_MIN_KB ]; then
      mlog "$MLOG/om_svc.log" "canlog: only $((fk / 1024)) MB free on /rw_data - logging stopped"
      echo "$(date '+%H:%M:%S') MARK under 200 MB free on /rw_data - logging stopped" >> "$CAP"; view "stopped (under 200 MB free on /rw_data)"; rm -f "$PIDF"; exit 0
    fi
    if [ "$(size "$CAP")" -gt $CAP_BYTES ]; then
      echo "$(date '+%H:%M:%S') MARK 40 MB cap reached - logging stopped" >> "$CAP"; view "stopped (40 MB cap)"; rm -f "$PIDF"; exit 0
    fi
    pass; view "ON since $(sed -n '1s/^# started //p' "$CAP")"
    sleep "${OM_CANLOG_EVERY:-30}"   # load: one dlt-convert index pass over the current trace file per interval
  done
}

case "${1:-state}" in
  on)
    running && { echo "CAN logging already on - $(cat "$CUR" 2>/dev/null)"; exit 0; }
    pid_clear "$PIDF" "$PAT"
    command -v dlt-convert >/dev/null 2>&1 || { echo "CAN logging unavailable: dlt-convert not found"; exit 0; }
    ls "$DLT"/*.dlt >/dev/null 2>&1 || { echo "CAN logging unavailable: no DLT offline trace in $DLT"; exit 0; }
    ck=$(can_kb); fk=$(free_kb)
    [ "$ck" -gt $CAN_MAX_KB ] && { echo "CAN logging not started: menu/can holds $((ck / 1024)) MB (over 150 MB) - export and delete old captures first"; exit 0; }
    [ "$fk" -lt $FREE_MIN_KB ] && { echo "CAN logging not started: only $((fk / 1024)) MB free on /rw_data (200 MB needed)"; exit 0; }
    CAP="$D/can-$(date +%Y%m%d-%H%M%S).txt"
    { echo "# started $(date '+%Y-%m-%d %H:%M:%S')"
      echo "# listen-only (DLT offline trace); columns: time type id data"; } > "$CAP"
    echo "$CAP" > "$CUR"; label "$CAP"
    SS=setsid; [ -x /usr/bin/setsid ] && SS=/usr/bin/setsid
    "$SS" sh "$0" keeper </dev/null >/dev/null 2>&1 &
    echo $! > "$PIDF"
    echo "CAN logging ON -> menu/can/$(basename "$CAP") (Logs > menu/log/can-log.log in ~30 s)"
    ;;
  keeper) keeper ;;
  off)
    running || { rm -f "$PIDF"; echo "CAN logging is off"; exit 0; }
    pid_kill "$PIDF" "$PAT" group
    CAP=$(cat "$CUR"); pass
    echo "$(date '+%H:%M:%S') MARK logging stopped" >> "$CAP"
    summary; view "stopped $(date '+%H:%M:%S')" "$RUN/canlog.sum"
    echo "CAN logging OFF - $(wc -l 2>/dev/null < "$CAP") lines in menu/can/$(basename "$CAP")"
    ;;
  mark) running || exit 0; shift; echo "$(date '+%H:%M:%S') MARK $*" >> "$(cat "$CUR")" ;;
  state) running && echo on || echo off ;;
  *) echo "usage: om_canlog.sh on|off|state|mark <text>" ;;
esac
exit 0
