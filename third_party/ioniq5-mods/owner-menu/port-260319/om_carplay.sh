#!/bin/sh
# om_carplay.sh on | off | busy | lock | age - the Owner page's CarPlay Start / Stop, one at a time.
# The handler takes the lock ($RUN/carplay.busy, a directory holding the pid) before it starts this
# script in the background; a second tap while it is held gets "busy". While it is held, om_ssh does
# not start its own AP (that would kill CarPlay's AP while it comes up).
#   on:  om_ssh release; iap2_bridge.sh on; om_ssh reclaim
#   off: iap2_bridge.sh off; om_ssh reclaim
# `age` prints how long (s) the lock has been held. `busy` exits 0 while a live om_carplay.sh holds the lock (pid + cmdline checked), else 1.
set -u
D=$(dirname "$0")
. "$D/om_lib.sh"
LK=$RUN/carplay.busy
BRIDGE=${OM_BRIDGE:-$OM/iap2/iap2_bridge.sh}

# carplay_busy: the lock is held by a live om_carplay.sh. A lock without a pid file is a tap in the
# middle of taking it: busy for 10 s, then stale
carplay_busy(){
  [ -d "$LK" ] || return 1
  pid_ok "$LK/pid" "*om_carplay.sh*" >/dev/null && return 0
  [ -s "$LK/pid" ] && return 1
  _lt=$(stat -c %Y "$LK" 2>/dev/null || echo 0); _nt=$(date +%s)
  [ $((_nt - _lt)) -lt 10 ] && [ $((_nt - _lt)) -ge 0 ]
}
# carplay_lock: take it (a stale one is taken over); 1 when a live run holds it
carplay_lock(){
  mkdir "$LK" 2>/dev/null && return 0
  carplay_busy && return 1
  rm -rf "$LK"; mkdir "$LK" 2>/dev/null
}

case "${1:-}" in
  busy) carplay_busy; exit $? ;;
  # for the handler: take the lock before starting `on`/`off` in the background
  lock) carplay_lock; exit $? ;;
  # seconds the lock has been held (the handler's "busy for ..." answer)
  age) _lt=$(stat -c %Y "$LK" 2>/dev/null || echo 0); _a=$(( $(date +%s) - _lt )); [ "$_a" -ge 0 ] || _a=0; echo "$_a"; exit 0 ;;
  on|off)
    # the handler took the lock (OM_CP_LOCKED=1); we write our pid at once. Run by hand: take it here
    if [ "${OM_CP_LOCKED:-}" != 1 ]; then
      carplay_lock || { echo "busy: a CarPlay start/stop is still running"; exit 1; }
    fi
    mkdir -p "$LK" 2>/dev/null; echo $$ > "$LK/pid"
    trap 'rm -rf "$LK"' EXIT
    mlog "$MLOG/om_svc.log" "carplay $1: start"
    export OM_CP_HOLDER=1   # om_ssh reclaim below runs inside this sequence: not refused by our own lock
    if [ "$1" = on ]; then
      sh "$D/om_ssh.sh" release; sh "$BRIDGE" on; r=$?; sh "$D/om_ssh.sh" reclaim
    else
      sh "$BRIDGE" off; r=$?; sh "$D/om_ssh.sh" reclaim
    fi
    mlog "$MLOG/om_svc.log" "carplay $1: done (rc $r)"
    ;;
  *) echo "usage: om_carplay.sh on|off|busy|lock|age"; exit 1 ;;
esac
exit 0
