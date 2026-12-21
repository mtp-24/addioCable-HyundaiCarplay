#!/bin/sh
# om_starkey.sh - the star buttons (steering wheel and infotainment panel), owner mode, Kia Sportage 260319.
#   om_starkey.sh on | off              the whole feature (flag menu/star/enabled + the watcher)
#   om_starkey.sh short_on | short_off  short press = play/pause        (flag menu/star/short)
#   om_starkey.sh long_on | long_off    long press  = open CarPlay      (flag menu/star/long)
#   om_starkey.sh state | restart | stop-watch | test-short | test-long | watch (internal)
# The flags are plain files: `touch`/`rm` over SSH works the same as the menu switches; the
# watcher reads them at every press. All off by default (see PORT-260319.md: verify first).
#
# The presses arrive on the system D-Bus as micom broadcasts (path /Can, interface
# com.lge.car.micom.can; nothing is written to CAN or sent back to micom). Recorded on the car with
# dbus-monitor, 2026-12-21:
#   steering-wheel star  NotifyKeySWRCEvent          02 01 ff down, 02 03 ff held ~1 s, 02 02 ff up
#   panel star           NotifyKeyFrontPannelEvent   17 01 01 down, 17 03 03 held ~1 s, 17 02 02 up
# The car itself sends the "03" (long press) while the key is held, before the up. So for both:
#   03 after a down = the long action (once per press; the up that follows does nothing)
#   up after a down with no 03 in between = the short action
# Sources: wheel_star=1 / panel_star=1 in settings.conf (both on by default); the overall star
# switch and the short / long switches apply to both. Other wheel keys (06, 08, 09 ...) are ignored.
# Ported from ioniq5-mods/owner-menu/om_starkey.sh; the pre-conditioning mode (raw Ioniq 5 CAN
# frames on /dev/ttyS1) is NOT ported (H3).
#
# Actions (menu/star/settings.conf, key=value, every value validated, see PORT-260319.md):
#   short: pp_method=assistant  session bus: <pp_dest> <pp_path> <pp_iface>.<pp_member> int32:<pp_action>
#                               default AppProjection ControllPlaybackFromAssistant(20 = PLAYPAUSE_TOGGLE)
#          pp_method=swrc       system bus: micommanager TestNotifyKeySWRCEvent(swrc_press), then
#                               (swrc_release) - micommanager re-emits it as NotifyKeySWRCEvent, no CAN
#          pp_method=owner      the home screen opens the Owner page;  pp_method=none
#   long:  cp_method=pp         session bus: AppProjection goToPPScreen (the Phone Projection screen)
#          cp_method=home       the home screen taps its own CarPlay entry (works while it is loaded)
#          cp_method=none
set -u
D=$(dirname "$0")
. "$D/om_lib.sh"
SD=$MENU/star; CONF=$SD/settings.conf; LOG=$MLOG/starkey.log
PIDF=$RUN/star.pid; PAT="*om_starkey.sh watch*"; CNT=$RUN/star.n
DBUS_SEND=${OM_DBUS_SEND:-dbus-send}
mkdir -p "$SD" 2>/dev/null
log(){ mlog "$LOG" "$*"; }
on_off(){ [ -f "$1" ] && echo on || echo off; }
running(){ pid_ok "$PIDF" "$PAT" >/dev/null; }
settings(){
  WHEEL_KEY=$(hexbyte "$(conf_get "$CONF" wheel_key 02 word)" 02)
  PANEL_KEY=$(hexbyte "$(conf_get "$CONF" panel_key "$(conf_get "$CONF" key 17 word)" word)" 17)
  WHEEL_ON=$(conf_get "$CONF" wheel_star 1 int); PANEL_ON=$(conf_get "$CONF" panel_star 1 int)
  PP_METHOD=$(conf_get "$CONF" pp_method assistant word)
  PP_DEST=$(conf_get "$CONF" pp_dest com.lge.hkmc.avn.appprojection dname)
  PP_PATH=$(conf_get "$CONF" pp_path /com/lge/hkmc/avn/appprojection dpath)
  PP_IFACE=$(conf_get "$CONF" pp_iface com.lge.hkmc.avn.appfunc.appInterface dname)
  PP_MEMBER=$(conf_get "$CONF" pp_member ControllPlaybackFromAssistant word)
  PP_ACTION=$(conf_get "$CONF" pp_action 20 int)
  SWRC_PRESS=$(conf_get "$CONF" swrc_press "" bytes)
  SWRC_RELEASE=$(conf_get "$CONF" swrc_release "" bytes)
  CP_METHOD=$(conf_get "$CONF" cp_method pp word)
  CP_DEST=$(conf_get "$CONF" cp_dest com.lge.hkmc.avn.appprojection dname)
  CP_PATH=$(conf_get "$CONF" cp_path /com/lge/hkmc/avn/appprojection dpath)
  CP_IFACE=$(conf_get "$CONF" cp_iface com.lge.hkmc.avn.appprojection dname)
  CP_MEMBER=$(conf_get "$CONF" cp_member goToPPScreen word)
}
# the home screen's counter (om_svc /starkey?wait): "<count> <uptime s> <kind>" (uptime: a clock
# change cannot make an old press look new)
bump(){ c=0; read -r c _a _k 2>/dev/null < "$CNT"; case "$c" in ''|*[!0-9]*) c=0 ;; esac
  echo "$((c + 1)) $(( $(now_cs) / 100 )) $1" > "$CNT.n" && mv -f "$CNT.n" "$CNT"; label "$CNT"; }
session(){ DBUS_SESSION_BUS_ADDRESS=$(session_bus); export DBUS_SESSION_BUS_ADDRESS; }

# hexbyte <value> <default>: two hex digits, lower case
hexbyte(){ case "$1" in [0-9a-fA-F][0-9a-fA-F]) echo "$1" | tr 'A-F' 'a-f' ;; *) echo "$2" ;; esac; }
act_short(){
  case "$PP_METHOD" in
    assistant) session
      r=$("$DBUS_SEND" --session --print-reply --reply-timeout=2000 --dest="$PP_DEST" "$PP_PATH" "$PP_IFACE.$PP_MEMBER" "int32:$PP_ACTION" 2>&1)
      log "short -> play/pause: $PP_DEST $PP_IFACE.$PP_MEMBER($PP_ACTION): rc=$? $(echo "$r" | tr '\n' ' ' | cut -c1-160)" ;;
    swrc)
      if [ -z "$SWRC_PRESS" ] || [ -z "$SWRC_RELEASE" ]; then log "short -> swrc: swrc_press / swrc_release not set in $CONF - nothing sent"; return 0; fi
      # never the wheel star itself: the watcher would take the injected key as a new press (a loop)
      _f1=$(echo "${SWRC_PRESS%%,*}" | sed 's/^0*//'); _f2=$(echo "${SWRC_RELEASE%%,*}" | sed 's/^0*//')
      if [ "${_f1:-0}" = "$((0x$WHEEL_KEY))" ] || [ "${_f2:-0}" = "$((0x$WHEEL_KEY))" ]; then
        log "short -> swrc: swrc_press / swrc_release start with the wheel star key ($((0x$WHEEL_KEY))) - refused (it would trigger itself)"; return 0; fi
      r=$("$DBUS_SEND" --system --print-reply --reply-timeout=2000 --dest=com.lge.car.micom /com/lge/car/micom com.lge.car.micom.can.TestNotifyKeySWRCEvent "array:byte:$SWRC_PRESS" 2>&1)
      sleep 0.1
      r2=$("$DBUS_SEND" --system --print-reply --reply-timeout=2000 --dest=com.lge.car.micom /com/lge/car/micom com.lge.car.micom.can.TestNotifyKeySWRCEvent "array:byte:$SWRC_RELEASE" 2>&1)
      log "short -> swrc key [$SWRC_PRESS]/[$SWRC_RELEASE]: $(echo "$r $r2" | tr '\n' ' ' | cut -c1-160)" ;;
    owner) bump owner; log "short -> Owner page (home screen)" ;;
    *) log "short: pp_method=$PP_METHOD - nothing" ;;
  esac
}
act_long(){
  case "$CP_METHOD" in
    pp) session
      r=$("$DBUS_SEND" --session --print-reply --reply-timeout=3000 --dest="$CP_DEST" "$CP_PATH" "$CP_IFACE.$CP_MEMBER" 2>&1)
      log "long -> open CarPlay: $CP_DEST $CP_IFACE.$CP_MEMBER: rc=$? $(echo "$r" | tr '\n' ' ' | cut -c1-160)" ;;
    home) bump carplay; log "long -> open CarPlay (home screen entry)" ;;
    *) log "long: cp_method=$CP_METHOD - nothing" ;;
  esac
}
# on_press <short|long> <source>: the switches are read now (a change over SSH applies to the next press)
on_press(){
  if [ ! -f "$SD/enabled" ]; then log "$2 star $1 press ignored (star button off)"; return 0; fi
  case "$1" in
    short) if [ -f "$SD/short" ]; then act_short; else log "$2 star short press - short action off"; fi ;;
    long)  if [ -f "$SD/long" ];  then act_long;  else log "$2 star long press - long action off"; fi ;;
  esac
}
start_watch(){
  running && return 0
  pid_clear "$PIDF" "$PAT"
  SS=setsid; [ -x /usr/bin/setsid ] && SS=/usr/bin/setsid
  "$SS" sh "$D/om_starkey.sh" watch </dev/null >/dev/null 2>&1 &
  return 0
}
stop_watch(){ pid_kill "$PIDF" "$PAT" group; }

case "${1:-state}" in
  on) : > "$SD/enabled"; label "$SD/enabled"; start_watch; log "star button: ON"
      echo "star button: ON (short: $(on_off "$SD/short"), long: $(on_off "$SD/long"))" ;;
  off) rm -f "$SD/enabled"; stop_watch; log "star button: OFF"; echo "star button: OFF" ;;
  short_on) : > "$SD/short"; log "short press action: ON"; echo "short press (play/pause): ON" ;;
  short_off) rm -f "$SD/short"; log "short press action: OFF"; echo "short press (play/pause): OFF" ;;
  long_on) : > "$SD/long"; log "long press action: ON"; echo "long press (open CarPlay): ON" ;;
  long_off) rm -f "$SD/long"; log "long press action: OFF"; echo "long press (open CarPlay): OFF" ;;
  state) echo "star=$(on_off "$SD/enabled") short=$(on_off "$SD/short") long=$(on_off "$SD/long") starwatch=$(running && echo on || echo off)" ;;
  restart) stop_watch; [ -f "$SD/enabled" ] && start_watch; echo "watcher $([ -f "$SD/enabled" ] && echo restarted || echo off)" ;;
  stop-watch) stop_watch ;;
  test-short) settings; act_short; tail -n 1 "$LOG" ;;
  test-long) settings; act_long; tail -n 1 "$LOG" ;;
  watch)
    running && exit 0
    echo $$ > "$PIDF"
    settings
    log "==== watcher started (pid $$, wheel star 0x$WHEEL_KEY: $([ "$WHEEL_ON" = 1 ] && echo on || echo off), panel star 0x$PANEL_KEY: $([ "$PANEL_ON" = 1 ] && echo on || echo off), short=$PP_METHOD, long=$CP_METHOD) ===="
    MON=${OM_DBUS_MONITOR:-dbus-monitor}
    n=0
    while [ $n -lt 20 ]; do
      "$MON" --system "type='signal',interface='com.lge.car.micom.can',member='NotifyKeySWRCEvent'" \
                      "type='signal',interface='com.lge.car.micom.can',member='NotifyKeyFrontPannelEvent'" 2>>"$LOG" |
      { src=""; wd=0; wl=0; pd=0; pl=0
        while IFS= read -r line; do
          case "$line" in
            signal*member=NotifyKeySWRCEvent*) src=""; [ "$WHEEL_ON" = 1 ] && src=wheel; continue ;;
            signal*member=NotifyKeyFrontPannelEvent*) src=""; [ "$PANEL_ON" = 1 ] && src=panel; continue ;;
            signal*|method*|error*) src=""; continue ;;
          esac
          [ -n "$src" ] || continue
          # the bytes on their own line ("   02 01 ff"), or on the "array of bytes [" line itself
          case "$line" in *"array of bytes ["*) line=${line#*"array of bytes ["} ;; esac
          line=${line%%]*}
          set -- $line
          [ $# -ge 2 ] || continue
          a=$(echo "$1" | tr 'A-F' 'a-f'); b=$2
          if [ "$src" = wheel ]; then [ "$a" = "$WHEEL_KEY" ] || continue; d=$wd; l=$wl
          else [ "$a" = "$PANEL_KEY" ] || continue; d=$pd; l=$pl; fi
          case "$b" in
            01) d=1; l=0 ;;                                                # down
            03) if [ "$d" = 1 ] && [ "$l" = 0 ]; then l=1; on_press long "$src" & fi ;;   # held (sent by the car)
            02) if [ "$d" = 1 ] && [ "$l" = 0 ]; then on_press short "$src" & fi; d=0; l=0 ;;  # up
          esac
          if [ "$src" = wheel ]; then wd=$d; wl=$l; else pd=$d; pl=$l; fi
          src=""   # one byte line per signal
        done; }
      n=$((n + 1)); log "dbus-monitor ended - restart $n/20 in 5 s"; sleep 5
    done
    log "watcher gave up after 20 dbus-monitor restarts"; rm -f "$PIDF" ;;
  *) echo "usage: om_starkey.sh on|off|short_on|short_off|long_on|long_off|state|restart|test-short|test-long"; exit 1 ;;
esac
exit 0
