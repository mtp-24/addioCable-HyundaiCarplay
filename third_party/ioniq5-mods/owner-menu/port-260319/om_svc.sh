#!/bin/sh
# om_svc.sh - the Owner menu's localhost helper (runs as root).  om_svc.sh start | stop | state
#
# The menu QML runs as App::home and cannot reach the system bus or run root tools; it asks this
# service over HTTP on 127.0.0.1:8771. Port of ioniq5-mods/owner-menu/om_svc.sh with the review
# fixes (owner-menu-port-notes.md H1/M1/lows):
#   - listens on 127.0.0.1 only; one instance (pid file in /run checked by cmdline + a start lock)
#   - every request needs the per-install token (menu/token, 0600, generated on the car by
#     iap2_bridge.sh menu-on and baked into the bound QML); see om_handler.sh
#   - the service process IS socat (exec-free: its pid is the one recorded), so `stop` only ever
#     kills our listener; the star-button watcher is a separate, separately tracked process
#   - bounded logs (om_lib.sh logcap)
# Started by iap2_bridge.sh (boot hook / menu-on); stopped by menu-off / uninstall.
set -u
D=$(dirname "$0")
. "$D/om_lib.sh"
PORT=8771
PIDF=$RUN/svc.pid
PAT="*socat*TCP-LISTEN:$PORT,bind=127.0.0.1*"
SLOG=$MLOG/om_svc.log
LOCK=$RUN/svc.lock

listening(){   # something (anyone) listens on 127.0.0.1:$PORT
  awk 'NR > 1 && $4 == "0A" && toupper($2) == "0100007F:2243" {f = 1} END {exit !f}' /proc/net/tcp 2>/dev/null
}

case "${1:-state}" in
  start)
    pid_ok "$PIDF" "$PAT" >/dev/null && { echo "om_svc already running"; exit 0; }
    if ! mkdir "$LOCK" 2>/dev/null; then
      lp=""; read -r lp 2>/dev/null < "$LOCK/pid"
      if [ -n "$lp" ] && kill -0 "$lp" 2>/dev/null; then echo "om_svc start already in progress"; exit 0; fi
      rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || { echo "om_svc start already in progress"; exit 0; }
    fi
    echo $$ > "$LOCK/pid"
    pid_clear "$PIDF" "$PAT"
    tok=""; read -r tok 2>/dev/null < "$MENU/token"
    case "$tok" in
      ????????????????????????????????) ;;
      *) mlog "$SLOG" "no valid token in $MENU/token - not started (run iap2_bridge.sh menu-on)"; rm -rf "$LOCK"; echo "om_svc: no token"; exit 1 ;;
    esac
    if listening; then
      mlog "$SLOG" "127.0.0.1:$PORT is already taken by another process - not started"
      rm -rf "$LOCK"; echo "om_svc: port $PORT busy"; exit 1
    fi
    SOCAT=socat; [ -x /usr/bin/socat ] && SOCAT=/usr/bin/socat
    # fork per connection, at most 4 at a time; the handler path is fixed (no request data here)
    "$SOCAT" "TCP-LISTEN:$PORT,bind=127.0.0.1,reuseaddr,fork,max-children=4" "SYSTEM:sh $D/om_handler.sh" \
      </dev/null >/dev/null 2>>"$SLOG" &
    echo $! > "$PIDF"
    mlog "$SLOG" "om_svc up on 127.0.0.1:$PORT (pid $!, uid $(id -u))"
    [ -f "$MENU/star/enabled" ] && sh "$D/om_starkey.sh" restart >/dev/null 2>&1
    rm -rf "$LOCK"
    echo "om_svc started"
    ;;
  stop)
    pid_kill "$PIDF" "$PAT"
    sh "$D/om_starkey.sh" stop-watch >/dev/null 2>&1
    rm -rf "$LOCK"
    mlog "$SLOG" "om_svc stopped"
    echo "om_svc stopped"
    ;;
  state)
    pid_ok "$PIDF" "$PAT" >/dev/null && echo on || echo off
    ;;
  *) echo "usage: om_svc.sh start|stop|state"; exit 1 ;;
esac
exit 0
