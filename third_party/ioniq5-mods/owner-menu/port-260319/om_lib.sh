#!/bin/sh
# om_lib.sh - shared helpers for the Owner menu port (Kia Sportage NQ5, Gen5W_L 260319).
# Sourced by the om_*.sh scripts; never run on its own. Derived from ioniq5-mods/owner-menu
# (GPL-3.0-or-later, see ../../SHARE-NOTES.md and NOTICE.md).
#
# Layout on the head unit (nothing outside /rw_data and /run is ever written):
#   /rw_data/om/menu            scripts, icons, token (0600), qml templates, settings
#   /rw_data/om/menu/live       the QML with the token baked in (bind-mounted over /app by
#                               iap2_bridge.sh menu-on / boot; never copied into /app)
#   /rw_data/om/menu/log        the menu's logs (bounded), shown on the Logs page
#   /run/om-menu                pid files, locks, bind bookkeeping (tmpfs: cleared at every boot)
# Car facts: /bin/sh is bash, BusyBox 1.23 awk/sed (never `awk -v`: it crashes there - values go
# through ENVIRON), no `timeout`, no udhcpd/dnsmasq, socat 1.7.3.
OM=${OM:-/rw_data/om}
MENU=${OM_MENU:-$OM/menu}
RUN=${OM_MRUN:-/run/om-menu}
MLOG=$MENU/log
mkdir -p "$MLOG" "$RUN" 2>/dev/null

# readable by AppHomeScreen (App::home) under Smack; best effort (the car may refuse relabels)
label(){ chsmack -a '*' "$@" 2>/dev/null; return 0; }

# logcap <file> [max bytes]: once a log grows past max (default 128 KB) keep its last half
logcap(){
  _lm=${2:-131072}
  _ls=$(( $(wc -c 2>/dev/null < "$1" || echo 0) + 0 ))
  if [ "$_ls" -gt "$_lm" ]; then
    tail -c $((_lm / 2)) "$1" > "$1.n" 2>/dev/null && mv -f "$1.n" "$1"
  fi
  return 0
}
# mlog <file> <text...>: one time-stamped line, then the size cap
mlog(){ _mf=$1; shift; echo "[$(date '+%m-%d %H:%M:%S' 2>/dev/null)] $*" >> "$_mf" 2>/dev/null; logcap "$_mf"; label "$_mf"; }

# pid_ok <pidfile> <cmdline glob>: prints the pid when it runs AND /proc/<pid>/cmdline still matches
# (a pid file that outlived its process - reboot, crash - may name an unrelated root process)
pid_ok(){
  _pp=""; read -r _pp 2>/dev/null < "$1"
  case "$_pp" in ''|*[!0-9]*) return 1 ;; esac
  # shellcheck disable=SC2254
  case "$(tr '\0' ' ' 2>/dev/null < "/proc/$_pp/cmdline")" in $2) echo "$_pp"; return 0 ;; esac
  return 1
}
# pid_kill <pidfile> <cmdline glob> [group]: stop it only while the cmdline matches; the file goes
pid_kill(){
  if _pk=$(pid_ok "$1" "$2"); then
    [ "${3:-}" = group ] && kill -TERM "-$_pk" 2>/dev/null
    kill -TERM "$_pk" 2>/dev/null
  fi
  rm -f "$1"
  return 0
}
# pid_clear <pidfile> <glob>: drop a pid file whose process is gone or is something else (M1)
pid_clear(){ pid_ok "$1" "$2" >/dev/null || rm -f "$1"; return 0; }

# the USB mount points (FAT/exFAT sticks); OM_PROC_MOUNTS for the desk tests
usb_mounts(){
  awk '$2 ~ "^/media/usb" || $2 ~ "^/run/media" || $2 ~ "^/mnt/usb" {print $2}' "${OM_PROC_MOUNTS:-/proc/mounts}" 2>/dev/null
}
# usb_path_ok <path>: prints the resolved path when it is a regular file on a USB mount
# (readlink -f first: a symlink on the stick that points into /rw_data or / is refused)
usb_path_ok(){
  case "$1" in ''|*'
'*) return 1 ;; esac
  _rp=$(readlink -f "$1" 2>/dev/null) || return 1
  [ -n "$_rp" ] && [ -f "$_rp" ] || return 1
  for _um in $(usb_mounts); do
    case "$_rp" in "$_um"/*) echo "$_rp"; return 0 ;; esac
  done
  return 1
}

# the head unit's session bus (NotificationManager, AppProjection); parsed, never sourced
session_bus(){
  [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && { echo "$DBUS_SESSION_BUS_ADDRESS"; return 0; }
  _sb=$(sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' /tmp/session_appmgr.env 2>/dev/null | head -n 1 | tr -d "\"'")
  [ -n "$_sb" ] || _sb=$(head -n 1 /tmp/session_appmgr 2>/dev/null)
  echo "$_sb"
}

# uptime in centiseconds, without a fork (OM_UPTIME_FILE for the desk tests)
now_cs(){
  _u=""; read -r _u _rest 2>/dev/null < "${OM_UPTIME_FILE:-/proc/uptime}"
  _s=${_u%%.*}; _f=${_u#*.}; [ "$_f" = "$_u" ] && _f=00
  _f=$(printf '%s00' "$_f" | cut -c1-2); _f=${_f#0}
  case "$_s" in ''|*[!0-9]*) _s=0 ;; esac
  case "$_f" in ''|*[!0-9]*) _f=0 ;; esac
  echo $((_s * 100 + _f))
}

# valid <type> <value>: int (digits), word (letters, digits, _ -), dname (a D-Bus name),
# dpath (a D-Bus object path), bytes (decimal byte list "23,1,1")
valid(){
  case "$1" in
    int)   case "$2" in ''|*[!0-9]*) return 1 ;; esac; [ ${#2} -le 9 ] ;;
    word)  case "$2" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac ;;
    dname) case "$2" in ''|.*|*..*|*[!A-Za-z0-9_.]*) return 1 ;; esac ;;
    dpath) case "$2" in /*) ;; *) return 1 ;; esac; case "$2" in *//*|*[!A-Za-z0-9_/]*) return 1 ;; esac ;;
    bytes) case "$2" in ''|,*|*,|*,,*|*[!0-9,]*) return 1 ;; esac ;;
    *) return 1 ;;
  esac
}
# conf_get <file> <key> <default> <type>: a validated value from a key=value file; a value that is
# not of the type is ignored (never evaluated) and the default is used
conf_get(){
  _cv=$(tr -d '\r' 2>/dev/null < "$1" | sed -n "s/^[[:space:]]*$2=//p" | tail -n 1 | sed 's/[[:space:]]*$//')
  if [ -n "$_cv" ] && valid "$4" "$_cv"; then echo "$_cv"; else echo "$3"; fi
}

# ---- wireless mode and phone-screen edits: the same files iap2_bridge.sh reads (wireless_mode,
# ui_off_reason). Saved settings live in $OM/iap2 (root-only); a stick file overrides them.
# mode_norm <value>: carplay | aa | both, the way iap2_bridge.sh's wireless_mode() reads it
mode_norm(){
  case "$1" in
    aa|AA|android-auto|android_auto|androidauto) echo aa ;;
    both|BOTH|all|ALL) echo both ;;
    *) echo carplay ;;
  esac
}
# mode_raw <file>: the first mode= value (CR / blanks stripped), empty when none
mode_raw(){ sed -n 's/^[[:space:]]*mode=//p' "$1" 2>/dev/null | tr -d '\r[:space:]' | head -n 1; }
# mode_saved: what $OM/iap2/mode.conf selects (no file / no value: carplay)
mode_saved(){ mode_norm "$(mode_raw "$OM/iap2/mode.conf")"; }
# mode_stick: the mode a USB stick's iap2_mode.conf forces (first stick with a value), else nothing
mode_stick(){
  for _ms in $(usb_mounts); do
    [ -f "$_ms/iap2_mode.conf" ] || continue
    _mv=$(mode_raw "$_ms/iap2_mode.conf"); [ -n "$_mv" ] && { mode_norm "$_mv"; return 0; }
  done
  return 1
}
# when_text: when a saved setting takes effect - bootrun only starts (and reads it) with Start at boot on
when_text(){ [ -f "$OM/iap2/autostart" ] && echo "applies at the next boot (or Start)" || echo "applies at the next Start"; }
mode_name(){ case "$1" in aa) echo "Android Auto" ;; both) echo "CarPlay + Android Auto" ;; *) echo "CarPlay" ;; esac; }
# mode_put <carplay|aa|both>: $OM/iap2/mode.conf = "mode=<m>", root 644, Smack '*', written to a
# temporary file in the same directory (fsync'd), then renamed over it
mode_put(){
  case "$1" in carplay|aa|both) ;; *) return 1 ;; esac
  _mt=$(mktemp "$OM/iap2/.mode.conf.XXXXXX" 2>/dev/null) || return 1
  if printf 'mode=%s\n' "$1" | dd of="$_mt" conv=fsync 2>/dev/null; then
    chown 0:0 "$_mt" 2>/dev/null
    chmod 644 "$_mt" && label "$_mt"   # Smack '*', as payload.sh's open_smack gives mode.conf
    # mv -T: a directory (or a link to one) at mode.conf is replaced, never moved into
    { [ -L "$OM/iap2/mode.conf" ] || [ -d "$OM/iap2/mode.conf" ]; } && rm -rf "$OM/iap2/mode.conf"
    mv -fT "$_mt" "$OM/iap2/mode.conf" && [ -f "$OM/iap2/mode.conf" ] && [ ! -L "$OM/iap2/mode.conf" ] && return 0
  fi
  rm -f "$_mt"; return 1
}
# phone-screen edits (iap2_bridge.sh popup_bind + bt_ui_bind): off while $OM/iap2/noui exists (saved),
# or while a stick carries iap2_noui (forced; the menu leaves that file alone)
phoneui_saved(){ [ -f "$OM/iap2/noui" ] && echo off || echo on; }
phoneui_forced(){
  for _ms in $(usb_mounts); do [ -f "$_ms/iap2_noui" ] && { echo stick; return 0; }; done
  echo none
}
