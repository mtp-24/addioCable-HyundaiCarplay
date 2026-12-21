#!/bin/sh
# om_handler.sh - one HTTP request to the Owner menu service (socat runs one per connection).
#
# Fixes over ioniq5-mods/owner-menu/om_svc.sh's handler (owner-menu-port-notes.md H1):
#   - GET only, request line read with a timeout, URL length capped
#   - the token (menu/token) is required on EVERY endpoint (?t=<token>); 403 otherwise
#   - query parameters are split on '&' with globbing off and matched against fixed names; every
#     value is checked against its own pattern; nothing from the request is ever eval'd or used in
#     arithmetic before it is checked to be digits; helper scripts get it only as quoted arguments
#   - /popup ms= is digits only (clamped 1000..30000)
#   - /runfile only runs a regular file whose readlink -f lies on a USB mount
#   - no pre-conditioning / remote climate / camera / fast-confirm endpoints (H3, M3)
#   - CarPlay buttons call addioCable's own iap2_bridge.sh (H2)
set -u
set -f
D=$(dirname "$0")
. "$D/om_lib.sh"
BRIDGE=${OM_BRIDGE:-$OM/iap2/iap2_bridge.sh}
IR=${OM_IAP2_RUN:-/run/iap2bt}
SLOG=$MLOG/om_svc.log
SS=setsid; [ -x /usr/bin/setsid ] && SS=/usr/bin/setsid
CR=$(printf '\r')

reply(){   # reply <code> <text>: the whole response, then this handler ends
  case "$1" in
    200) st="200 OK" ;; 400) st="400 Bad Request" ;; 403) st="403 Forbidden" ;; 404) st="404 Not Found" ;;
    405) st="405 Method Not Allowed" ;; 414) st="414 URI Too Long" ;; *) st="503 Service Unavailable" ;;
  esac
  shift
  printf 'HTTP/1.0 %s\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n%s\n' "$st" "$*"
  exit 0
}
safe(){ printf '%s' "$1" | tr -cd 'A-Za-z0-9/_.=-' | cut -c1-60; }   # for log lines only
on_off(){ [ -e "$1" ] && echo on || echo off; }
# b64dec <value> <max chars>: the decoded bytes, or failure (Qt.btoa output, %2B/%2F/%3D tolerated)
# pct_dec <text>: %XX decoded (two hex digits each, %00 refused); any other % or a backslash fails
pct_dec(){
  case "$1" in *\\*) return 1 ;; esac
  _pe=$(printf '%s' "$1" | sed 's/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')
  case "$_pe" in *%*|*'\x00'*) return 1 ;; esac
  printf '%b' "$_pe"
}
b64dec(){
  _b=$(printf '%s' "$1" | sed 's/%2[Bb]/+/g; s/%2[Ff]/\//g; s/%3[Dd]/=/g')
  case "$_b" in ''|*[!A-Za-z0-9+/=]*) return 1 ;; esac
  [ ${#_b} -le "$2" ] || return 1
  printf '%s' "$_b" | base64 -d 2>/dev/null
}

# ---- the request line ("GET /path?query HTTP/1.1"); headers are not needed ----
line=""
read -r -t 5 -n 8192 line || [ -n "$line" ] || exit 0
[ ${#line} -lt 8192 ] || reply 414 "request too long"
line=${line%"$CR"}
method=${line%% *}; rest=${line#* }; url=${rest%% *}
[ "$method" = GET ] || reply 405 "GET only"
[ ${#url} -le 6144 ] || reply 414 "request too long"
path=${url%%\?*}; q=""
case "$url" in *\?*) q=${url#*\?} ;; esac

P_t=""; P_on=""; P_op=""; P_b64=""; P_ms=""; P_wait=""; P_mark=""; P_set=""; P_n=""; P_m=""
OIFS=$IFS; IFS='&'
for kv in $q; do
  k=${kv%%=*}; v=""; [ "$k" != "$kv" ] && v=${kv#*=}
  case "$k" in
    t) P_t=$v ;; on) P_on=$v ;; op) P_op=$v ;; b64) P_b64=$v ;; ms) P_ms=$v ;;
    wait) P_wait=$v ;; mark) P_mark=$v ;; set) P_set=$v ;; n) P_n=$v ;; m) P_m=$v ;;
  esac
done
IFS=$OIFS

# ---- the token, on every endpoint ----
TOKEN=""; read -r TOKEN 2>/dev/null < "$MENU/token"
case "$TOKEN" in
  ????????????????????????????????) ;;
  *) reply 503 "Owner menu not set up (no token) - run iap2_bridge.sh menu-on" ;;
esac
if [ "$P_t" != "$TOKEN" ]; then
  mlog "$SLOG" "rejected $(safe "$path"): bad or missing token (peer ${SOCAT_PEERADDR:-?})"
  reply 403 "forbidden"
fi

onoff_param(){ case "$P_on" in 0|1) ;; *) reply 400 "on=0 or on=1" ;; esac; }

case "$path" in
  /status)
    reply 200 "service up"
    ;;
  /state)
    # the bound home screen asks for /state when it loads: proof the menu works - boot trial back to 0
    if [ "$(cat "$MENU/boot.trial" 2>/dev/null)" != 0 ]; then   # durable: fsync'd, then renamed
      printf '0\n' | dd of="$MENU/boot.trial.new" conv=fsync 2>/dev/null && mv -f "$MENU/boot.trial.new" "$MENU/boot.trial"
    fi
    cp=off; p=""; read -r p 2>/dev/null < "$IR/pid"
    case "$p" in ''|*[!0-9]*) ;; *) kill -0 "$p" 2>/dev/null && cp=on ;; esac
    s_ssh=$(sh "$D/om_ssh.sh" state 2>/dev/null | tail -n 1)
    s_can=$(sh "$D/om_canlog.sh" state 2>/dev/null | tail -n 1)
    s_star=$(sh "$D/om_starkey.sh" state 2>/dev/null | tail -n 1)
    net=$(tr -cd 'A-Za-z0-9|._-' 2>/dev/null < "$RUN/ssh.net" | cut -c1-80)
    ms=$(mode_stick) || ms=none
    reply 200 "carplay=$cp autostart=$(on_off "$OM/iap2/autostart") notice=$(on_off "$OM/iap2/notice_confirm") mode=$(mode_saved) modestick=$ms phoneui=$(phoneui_saved) phoneuiforced=$(phoneui_forced) ssh=${s_ssh:-off} canlog=${s_can:-off} ${s_star:-star=off short=off long=off} sshnet=$net"
    ;;
  /carplay)
    [ -f "$BRIDGE" ] || reply 200 "wireless CarPlay (addioCable) is not installed ($BRIDGE missing)"
    case "$P_op" in
      on|off)   # one start/stop at a time (L9): the lock is taken here, om_carplay.sh holds it to the end
           if ! sh "$D/om_carplay.sh" lock; then
             ca=$(sh "$D/om_carplay.sh" age 2>/dev/null); case "$ca" in ''|*[!0-9]*) ca=0 ;; esac
             if [ "$ca" -ge 60 ]; then ca="$((ca / 60)) min"; else ca="$ca s"; fi
             reply 200 "busy for $ca - a wireless CarPlay start/stop is still running (Logs > iap2-bridge-*.log); restart the head unit if it seems stuck"
           fi
           OM_CP_LOCKED=1 "$SS" sh "$D/om_carplay.sh" "$P_op" </dev/null >/dev/null 2>&1 &
           [ "$P_op" = on ] && reply 200 "wireless CarPlay starting (~1 min) - progress: Logs > iap2-bridge-on.log"
           reply 200 "wireless CarPlay stopping - stock until Start or the next boot (start at boot: $(on_off "$OM/iap2/autostart"))" ;;
      status) "$SS" sh "$BRIDGE" status </dev/null >/dev/null 2>&1 &
           reply 200 "capturing wireless CarPlay status - Logs > iap2-bridge-status.log" ;;
      autostart1) : > "$OM/iap2/autostart" && echo 0 > "$OM/iap2/boot.trial" 2>/dev/null
           mlog "$SLOG" "CarPlay start at boot: ON"
           reply 200 "start at boot: ON (from the next boot)" ;;
      autostart0) rm -f "$OM/iap2/autostart"
           mlog "$SLOG" "CarPlay start at boot: OFF"
           reply 200 "start at boot: OFF (a running bridge keeps running until Stop or a reboot)" ;;
      *) reply 400 "op=on|off|status|autostart1|autostart0" ;;
    esac
    ;;
  /notice)   # addioCable's start-up notice auto-confirm flag (replaces upstream om_fastconfirm, M3)
    onoff_param
    [ -d "$OM/iap2" ] || reply 200 "wireless CarPlay (addioCable) is not installed"
    if [ "$P_on" = 1 ]; then : > "$OM/iap2/notice_confirm"; else rm -f "$OM/iap2/notice_confirm"; fi
    mlog "$SLOG" "start-up notice auto-confirm: $(on_off "$OM/iap2/notice_confirm")"
    reply 200 "start-up notice auto-confirm: $(on_off "$OM/iap2/notice_confirm") (takes effect at the next boot)"
    ;;
  /mode)   # the wireless mode for the next boot: $OM/iap2/mode.conf (what payload.sh's mode-* markers write)
    case "$P_m" in carplay|aa|both) ;; *) reply 400 "m=carplay|aa|both" ;; esac
    [ -d "$OM/iap2" ] || reply 200 "wireless CarPlay (addioCable) is not installed"
    if ! mode_put "$P_m"; then
      mlog "$SLOG" "wireless mode: writing $P_m FAILED"
      reply 200 "wireless mode: saving FAILED - unchanged ($(mode_name "$(mode_saved)"))"
    fi
    mlog "$SLOG" "wireless mode: $P_m (from the next boot / Start)"
    msg="Wireless mode: $(mode_name "$P_m") $(printf '\342\200\224') $(when_text)"
    "$SS" sh "$D/om_popup.sh" "Owner menu" "$msg" 6000 </dev/null >/dev/null 2>&1 &
    if ms=$(mode_stick); then
      reply 200 "$msg - but the USB stick's iap2_mode.conf ($(mode_name "$ms")) overrides it while it is plugged in"
    fi
    reply 200 "$msg"
    ;;
  /phoneui)   # phone-screen edits (phone-list CarPlay / AA button + wireless pop-up text): $OM/iap2/noui
    onoff_param
    [ -d "$OM/iap2" ] || reply 200 "wireless CarPlay (addioCable) is not installed"
    rm -f "$OM/iap2/noui"   # also when switching off: a planted link is replaced, never written through
    [ "$P_on" = 1 ] || : > "$OM/iap2/noui"
    mlog "$SLOG" "phone-screen edits: $(phoneui_saved)"
    m="phone-screen edits: $(phoneui_saved) ($(when_text))"
    [ "$(phoneui_forced)" = stick ] && m="$m - but iap2_noui on the USB stick keeps them off while it is plugged in"
    reply 200 "$m"
    ;;
  /ssh)
    onoff_param
    if [ "$P_on" = 1 ]; then
      "$SS" sh "$D/om_ssh.sh" start </dev/null >/dev/null 2>&1 &
      reply 200 "SSH starting - a pop-up says where to connect (detail: Logs > menu/log/om_ssh.log)"
    else
      "$SS" sh "$D/om_ssh.sh" stop </dev/null >/dev/null 2>&1 &
      reply 200 "SSH stopping"
    fi
    ;;
  /canlog)
    if [ -n "$P_mark" ]; then
      w=$(printf '%s' "$P_mark" | tr -cd 'A-Za-z0-9_.-' | cut -c1-40)
      sh "$D/om_canlog.sh" mark "$w" >/dev/null 2>&1; reply 200 "marked $w"
    fi
    onoff_param
    if [ "$P_on" = 1 ]; then reply 200 "$(sh "$D/om_canlog.sh" on 2>&1 | tail -n 1)"
    else reply 200 "$(sh "$D/om_canlog.sh" off 2>&1 | tail -n 1)"; fi
    ;;
  /pagefull)   # the bound home screen found no free cell for Owner / Logs on the last menu page
    case "$P_n" in [1-9]) ;; *) reply 400 "n=1..9" ;; esac
    last=$(cat "$RUN/pagefull.n" 2>/dev/null); echo "$P_n" > "$RUN/pagefull.n"
    # One pop-up per boot (and after each menu-on). The marker $RUN/pagefull.shown is taken
    # atomically (up to 4 handlers run at once) and stays empty while om_popup.sh is trying (about
    # 20 s when NotificationManager is missing, up to about 80 s when it is registered but does not
    # answer: 20 tries of up to 3 s reply timeout + 1 s); it gets "shown" on success. A failed pop-up (NotificationManager not up yet early in
    # boot) gives it back, so the home screen's next repeat tries again - after 3 failures it is kept
    # as "gave-up" and logged once. Answers: "noted" = took the marker, the pop-up is starting;
    # "pending" = the pop-up is being tried; "already" = shown (or given up): the home screen stops
    # repeating only on "already". Logged when the marker is taken or the count changes.
    if ( set -C; : > "$RUN/pagefull.shown" ) 2>/dev/null; then
      mlog "$MLOG/menu.log" "home screen: the last menu page is full - $P_n of the Owner/Logs entries not shown (move an icon to another page)"
      "$SS" sh -c '. "$1/om_lib.sh"
        if sh "$1/om_popup.sh" "Owner menu" "Owner menu: the last home-screen menu page is full - move an icon to another page to make room for Owner and Logs" 12000; then
          echo shown > "$2/pagefull.shown"
        else
          f=$(cat "$2/pagefull.fails" 2>/dev/null); case "$f" in ""|*[!0-9]*) f=0 ;; esac; f=$((f + 1)); echo "$f" > "$2/pagefull.fails"
          if [ "$f" -ge 3 ]; then
            echo gave-up > "$2/pagefull.shown"
            mlog "$MLOG/menu.log" "home screen: the last menu page is full - the pop-up failed $f times, not trying again this boot"
          else rm -f "$2/pagefull.shown"; fi
        fi' om_pagefull "$D" "$RUN" </dev/null >/dev/null 2>&1 &
      reply 200 "noted"
    fi
    [ "$P_n" = "$last" ] || mlog "$MLOG/menu.log" "home screen: the last menu page is full - now $P_n of the Owner/Logs entries not shown"
    [ -s "$RUN/pagefull.shown" ] && reply 200 "already"
    reply 200 "pending"
    ;;
  /popup)
    t=$(b64dec "$P_b64" 2048) || reply 400 "b64= missing or not base64"
    ms=6000
    case "$P_ms" in ''|*[!0-9]*) ;; *) [ ${#P_ms} -le 5 ] && ms=$P_ms ;; esac
    [ "$ms" -lt 1000 ] && ms=1000; [ "$ms" -gt 30000 ] && ms=30000
    title=$(printf '%s\n' "$t" | head -n 1); text=$(printf '%s\n' "$t" | tail -n +2)
    "$SS" sh "$D/om_popup.sh" "$title" "$text" "$ms" </dev/null >/dev/null 2>&1 &
    reply 200 "pop-up requested"
    ;;
  /files)
    reply 200 "$(sh "$D/om_logs.sh" list 2>/dev/null)"
    ;;
  /exportlog)
    if [ -n "$P_b64" ]; then
      b64dec "$P_b64" 6000 > "$RUN/export.sel" || reply 400 "b64= not base64"
      reply 200 "$(sh "$D/om_logs.sh" export "$RUN/export.sel" 2>/dev/null | tail -n 1)"
    fi
    reply 200 "$(sh "$D/om_logs.sh" export 2>/dev/null | tail -n 1)"
    ;;
  /deletelog)
    b64dec "$P_b64" 6000 > "$RUN/delete.sel" || reply 400 "b64= missing or not base64"
    reply 200 "$(sh "$D/om_logs.sh" delete "$RUN/delete.sel" 2>/dev/null | tail -n 1)"
    ;;
  /clearlogs)
    reply 200 "$(sh "$D/om_logs.sh" clear 2>/dev/null | tail -n 1)"
    ;;
  /usbpath)
    reply 200 "$(usb_mounts | head -n 1)"
    ;;
  /runfile)
    p=$(b64dec "$P_b64" 4096) || reply 400 "b64= missing or not base64"
    p=${p#file://}
    p=$(pct_dec "$p") || reply 400 "bad %-escape in the path"
    if ! rp=$(usb_path_ok "$p"); then
      mlog "$SLOG" "runfile refused (not a file on a USB mount): $(safe "$p")"
      reply 403 "refused: only a file on the USB stick can be run"
    fi
    "$SS" sh "$D/om_runfile.sh" "$rp" </dev/null >/dev/null 2>&1 &
    reply 200 "running $(basename "$rp") - a pop-up says when it has finished; output in Logs > menu/log/usb-run.log"
    ;;
  /starkey)
    if [ -n "$P_set" ]; then
      case "$P_set" in
        on|off|short_on|short_off|long_on|long_off) reply 200 "$(sh "$D/om_starkey.sh" "$P_set" 2>&1 | tail -n 1)" ;;
        *) reply 400 "set=on|off|short_on|short_off|long_on|long_off" ;;
      esac
    fi
    # the home screen's long poll: answers "<count> <s since> <kind>" once the count is not <wait>
    # (or after ~24 s); one waiter at a time, one 1 s sleep per second (no busy loop)
    case "$P_wait" in -1) ;; ''|*[!0-9]*) reply 400 "wait=<count> or wait=-1" ;; *) [ ${#P_wait} -le 9 ] || reply 400 "wait too long" ;; esac
    if mkdir "$RUN/starwait.lock" 2>/dev/null || { lp=""; read -r lp 2>/dev/null < "$RUN/starwait.lock/pid"; ! kill -0 "${lp:-0}" 2>/dev/null && rm -rf "$RUN/starwait.lock" && mkdir "$RUN/starwait.lock" 2>/dev/null; }; then
      echo $$ > "$RUN/starwait.lock/pid"
      i=0
      while [ $i -lt 24 ]; do
        c=0; a=0; kd=none; read -r c a kd 2>/dev/null < "$RUN/star.n"
        [ "${c:-0}" != "$P_wait" ] && break
        sleep 1; i=$((i + 1))
      done
      rm -rf "$RUN/starwait.lock"
    else
      sleep 1   # another waiter holds the lock: answer after a pause, never in a tight loop
    fi
    c=0; a=0; kd=none; read -r c a kd 2>/dev/null < "$RUN/star.n"
    case "$c" in ''|*[!0-9]*) c=0 ;; esac; case "$a" in ''|*[!0-9]*) a=0 ;; esac
    case "$kd" in owner|carplay) ;; *) kd=none ;; esac
    now=$(( $(now_cs) / 100 )); age=$((now - a)); { [ "$a" = 0 ] || [ "$age" -lt 0 ]; } && age=99999
    reply 200 "$c $age ${kd:-none}"
    ;;
  *)
    reply 404 "unknown request"
    ;;
esac
