#!/bin/sh
# om_ssh.sh start | stop | stop-dropbear | release | reclaim | where | state - root SSH (dropbear, key only) for
# owner diagnostics on the Kia Sportage 260319. Port of ioniq5-mods/owner-menu/om_ssh.sh.
#
# Where SSH listens: on the access point that is already on air - normally addioCable's own
# wireless CarPlay AP (its firewall already accepts the AP subnet), so join that network and
# `ssh -p 2222 root@<its IP>` (port= in menu/ssh/ap.conf, 1024-65535). Only when no AP is on air AND the owner has written menu/ssh/ap.conf
# (ssid=, psk= of 8..63 characters, optional port=) does it bring up its own AP. There is NO
# built-in passphrase (review: upstream shipped a default PSK).
# Fixes over upstream: country from addioCable's extra.conf country= (else AU, this car), every
# iptables rule added with -C first and removed on stop, DHCP for our own AP from addioCable's
# `iap2bt dhcpd` (the unit has no udhcpd/dnsmasq), our dropbear tracked by its own pid file (no
# pidof-kill of other dropbears), no chmod of / or /rw_data (a writable home is reported instead).
# Needs (not shipped in the repo): menu/ssh/dropbearmulti (static dropbear) and
# menu/ssh/authorized_keys (the owner's public key) - see PORT-260319.md.
set -u
D=$(dirname "$0")
. "$D/om_lib.sh"
SD=$MENU/ssh; LOG=$MLOG/om_ssh.log; DBLOG=$MLOG/dropbear.log; NETF=$RUN/ssh.net   # /run: never outlives a boot
WIFIOFF=$SD/.connman-wifi-off   # we turned connman's Wi-Fi off (persistent in connman): restored on stop / next boot
BIN=$SD/dropbearmulti; HOSTKEY=$SD/dropbear_ed25519_host_key; AUTHF=$SD/authorized_keys; APCONF=$SD/ap.conf
PWF=$SD/passwd; PWG=$SD/passwd.global; SHF=$SD/shells
PWORIG=$RUN/passwd.orig   # the /tmp/passwd backup lives in /run: one from an earlier boot can never be restored
NSHOME=$SD/home; PASSWD=${OM_PASSWD:-/etc/passwd}; UNSHARE=${OM_UNSHARE:-/usr/bin/unshare}
DBPID=$RUN/dropbear.pid; DBPAT="*dropbearmulti dropbear *"
DHPID=$RUN/ssh-dhcpd.pid; DHPAT="*iap2bt dhcpd *ssh-dhcpd.conf*"
WPACONF=$RUN/ssh-ap.conf
AP_IF=wlan0; AP_IP=192.168.44.1; AP_FREQ=2437
mkdir -p "$SD" 2>/dev/null
log(){ mlog "$LOG" "$*"; }

AP_COUNTRY=$(conf_get "$OM/iap2/extra.conf" country AU word)
case "$AP_COUNTRY" in [A-Z][A-Z]) ;; *) AP_COUNTRY=AU ;; esac
AP_SSID=$(tr -d '\r' 2>/dev/null < "$APCONF" | sed -n 's/^ssid=//p' | tail -n 1 | tr -cd 'A-Za-z0-9_.-' | cut -c1-32)
AP_PSK=$(tr -d '\r' 2>/dev/null < "$APCONF" | sed -n 's/^psk=//p' | tail -n 1)
SSH_PORT=$(conf_get "$APCONF" port 2222 int)
[ "$SSH_PORT" -ge 1024 ] 2>/dev/null && [ "$SSH_PORT" -le 65535 ] || SSH_PORT=2222

own_ap_ok(){
  [ -n "$AP_SSID" ] || return 1
  case "$AP_PSK" in *'"'*|*'\'*) return 1 ;; esac
  [ ${#AP_PSK} -ge 8 ] && [ ${#AP_PSK} -le 63 ]
}
fw(){   # fw add|del <iptables rule args...>: never a duplicate (-C), removed on stop
  _op=$1; shift
  if [ "$_op" = add ]; then iptables -C INPUT "$@" 2>/dev/null || iptables -I INPUT "$@" 2>/dev/null
  else while iptables -D INPUT "$@" 2>/dev/null; do :; done; fi
}

# root's real home (from passwd)
root_home(){ _rh=$(awk -F: '$1=="root"{print $6}' "$PASSWD" 2>/dev/null); echo "${_rh:-/home/root}"; }
# the key goes into a home of our own ($NSHOME), which only dropbear's private mount namespace sees as
# root's home (its passwd copy says so) - root's real ~/.ssh is not touched. Without a namespace the
# key is copied into the real home by the fallback in start_ssh and removed again at stop (remove_key)
install_key(){
  [ -s "$AUTHF" ] || { log "FATAL no $AUTHF (the owner's public key)"; return 1; }
  mkdir -p "$NSHOME/.ssh" 2>/dev/null || { log "FATAL cannot create $NSHOME/.ssh"; return 1; }
  cp "$AUTHF" "$NSHOME/.ssh/authorized_keys" 2>/dev/null || { log "FATAL cannot write $NSHOME/.ssh/authorized_keys"; return 1; }
  chown root:root "$NSHOME" "$NSHOME/.ssh" "$NSHOME/.ssh/authorized_keys" 2>/dev/null
  chmod 700 "$NSHOME" "$NSHOME/.ssh"; chmod 600 "$NSHOME/.ssh/authorized_keys"
}
# root's real authorized_keys goes when it is byte-identical to ours (put there by the no-namespace
# fallback or an older version); anything else in it is never touched
remove_key(){
  _rk="$(root_home)/.ssh/authorized_keys"
  [ -f "$_rk" ] && [ -s "$AUTHF" ] && cmp -s "$_rk" "$AUTHF" && rm -f "$_rk" && log "removed our key from $_rk"
  return 0
}
gen_hostkey(){
  [ -x "$BIN" ] || { log "FATAL dropbear binary missing at $BIN"; return 1; }
  [ -f "$HOSTKEY" ] || "$BIN" dropbearkey -t ed25519 -f "$HOSTKEY" >> "$LOG" 2>&1
  [ -f "$HOSTKEY" ] || { log "FATAL host key generation failed"; return 1; }
  chmod 600 "$HOSTKEY"
}
# an access point on air that we did not start (addioCable's CarPlay AP): prints "<ssid>|<ip>"
other_ap(){
  iw dev "$AP_IF" info 2>/dev/null | grep -q 'type AP' || return 1
  found=""
  for p in $(pidof wpa_supplicant 2>/dev/null); do
    case "$(tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline")" in *" -u"*|*"-e /rw_data/wifi"*|*"$WPACONF"*) ;; *) found=1 ;; esac
  done
  [ -n "$found" ] || return 1
  ssid=$(iw dev "$AP_IF" info 2>/dev/null | sed -n 's/^[[:space:]]*ssid //p' | head -n 1 | tr -cd 'A-Za-z0-9_.-')
  ip=$(ip -4 -o addr show dev "$AP_IF" 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}')
  echo "${ssid:-?}|${ip:-?}"
}
own_pids(){
  for p in $(pidof wpa_supplicant 2>/dev/null); do
    case "$(tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline")" in *"$WPACONF"*) echo "$p" ;; esac
  done
}
# CarPlay is bringing its Wi-Fi up (or runs): its bootrun, AP keeper or iap2bt is alive (pid file AND
# cmdline), or the menu's CarPlay Start/Stop holds its lock. Prints what was found
IAP2R=${OM_IAP2_RUN:-/run/iap2bt}
carplay_wifi_busy(){
  for _x in "bootrun.pid|*iap2_bridge.sh*bootrun*" "apkeeper.pid|*iap2_bridge.sh*apkeeper*" "pid|*iap2bt run *"; do
    pid_ok "$IAP2R/${_x%%|*}" "${_x#*|}" >/dev/null && { echo "${_x%%|*}"; return 0; }
  done
  # om_carplay.sh's own reclaim runs while it holds the lock (OM_CP_HOLDER=1): not refused by it
  [ "${OM_CP_HOLDER:-}" = 1 ] && return 1
  sh "$D/om_carplay.sh" busy 2>/dev/null && { echo carplay.busy; return 0; }
  return 1
}
start_ap(){
  own_ap_ok || { log "no AP on air and no usable $APCONF (ssid=, psk= of 8..63 chars) - not starting an AP"; return 1; }
  # never while CarPlay brings its AP up: killing wpa_supplicant here would take CarPlay's AP down
  # AP_WAIT tells `start` why: only the menu's CarPlay Start/Stop (carplay.busy) calls reclaim at its
  # end, so only then does SSH follow by itself; CarPlay's own bootrun / keeper / iap2bt do not
  if _cb=$(carplay_wifi_busy); then
    if [ "$_cb" = carplay.busy ]; then AP_WAIT=follow; _pb="CarPlay Start/Stop is running - SSH starts with wireless CarPlay"
    else AP_WAIT=again; _pb="CarPlay is bringing up its Wi-Fi - tap SSH again once wireless CarPlay is up"; fi
    log "CarPlay is bringing up its Wi-Fi ($_cb) - own AP not started ($_pb)"
    # `start` shows its own result pop-up with the same text
    [ "$CMD" = start ] || ( OM_POPUP_WAIT=10 sh "$D/om_popup.sh" "SSH not started" "$_pb" 8000 >/dev/null 2>&1 & )
    return 1
  fi
  connmanctl disable wifi >/dev/null 2>&1 && : > "$WIFIOFF"
  rfkill unblock wifi 2>/dev/null
  for p in $(pidof wpa_supplicant 2>/dev/null); do kill "$p" 2>/dev/null; done
  ip link set "$AP_IF" up 2>/dev/null
  ( umask 077; printf '%s\n' "ctrl_interface=$RUN/wpa_ssh" "update_config=0" "country=$AP_COUNTRY" "network={" \
      "    ssid=\"$AP_SSID\"" "    mode=2" "    frequency=$AP_FREQ" "    key_mgmt=WPA-PSK" "    proto=RSN" \
      "    pairwise=CCMP" "    psk=\"$AP_PSK\"" "}" > "$WPACONF" )
  /usr/sbin/wpa_supplicant -B -i "$AP_IF" -c "$WPACONF" -Dnl80211 >> "$LOG" 2>&1
  sleep 2
  ip addr add "$AP_IP/24" dev "$AP_IF" 2>/dev/null
  log "own AP up: ssid=$AP_SSID country=$AP_COUNTRY freq=$AP_FREQ ip=$AP_IP"
  # DHCP: addioCable's iap2bt has a small server (iap2bt dhcpd <conf>, serves wifi_iface's subnet)
  IB=""; for b in "$OM/b/iap2bt" "$OM/iap2/b/iap2bt" "$OM/iap2/iap2bt"; do [ -x "$b" ] && { IB=$b; break; }; done
  if [ -n "$IB" ]; then
    echo "wifi_iface=$AP_IF" > "$RUN/ssh-dhcpd.conf"
    pid_kill "$DHPID" "$DHPAT"
    setsid "$IB" dhcpd "$RUN/ssh-dhcpd.conf" >> "$LOG" 2>&1 < /dev/null &
    echo $! > "$DHPID"; log "DHCP: iap2bt dhcpd on $AP_IF"
  else
    log "DHCP: no iap2bt found - set the laptop to ${AP_IP%.*}.2/24, gateway $AP_IP"
  fi
  fw add -i "$AP_IF" -p udp --dport 67 -j ACCEPT
  return 0
}
start_ssh(){   # start_ssh <listen ip>: dropbear on that address only
  case "${1:-}" in [0-9]*.[0-9]*.[0-9]*.[0-9]*) ;; *) log "no Wi-Fi address to listen on - dropbear not started"; pid_kill "$DBPID" "$DBPAT"; return 1 ;; esac
  install_key || return 1
  gen_hostkey || return 1
  pid_kill "$DBPID" "$DBPAT"
  : > "$DBLOG"
  # secure-console boot gives root /usr/sbin/nologin in /tmp/passwd: dropbear refuses it. A copy with
  # /bin/sh (and $NSHOME as root's home, where the key is) is bound over /etc/passwd + /etc/shells in
  # a private mount namespace (dropbear only). Without one, a copy with /bin/sh and the real home goes
  # into /tmp/passwd until SSH off (restore_pw) and the key into the real ~/.ssh (remove_key at stop)
  H=$NSHOME awk -F: 'BEGIN{OFS=":"} $1=="root"{$6=ENVIRON["H"]; $7="/bin/sh"} {print}' "$PASSWD" > "$PWF"
  awk -F: 'BEGIN{OFS=":"} $1=="root"{$7="/bin/sh"} {print}' "$PASSWD" > "$PWG"
  printf '/bin/sh\n/bin/bash\n' > "$SHF"
  if "$UNSHARE" -m true 2>/dev/null; then NS="$UNSHARE -m"; MODE=ns; else NS=""; MODE=global; fi
  remove_key   # a copy in the real home from an earlier fallback run: gone before this start
  SS=setsid; [ -x /usr/bin/setsid ] && SS=/usr/bin/setsid
  RH=$(root_home)
  # shellcheck disable=SC2086
  "$SS" $NS sh -c '
    if [ "$1" = ns ] && mount --bind "$2" /etc/passwd && mount --bind "$4" /etc/shells; then
      echo "om: root shell /bin/sh and the key for dropbear only (private mount namespace)"
    else
      [ "$1" = ns ] && umount /etc/passwd 2>/dev/null
      [ -f "$5" ] || { cp /tmp/passwd "$5"; cp /tmp/shells "$5.shells"; }
      cat "$3" > /tmp/passwd; cat "$4" > /tmp/shells
      if [ -e "$7/.ssh/authorized_keys" ]; then echo "om: $7/.ssh/authorized_keys exists and differs from ours - left as is (our key NOT added)"
      else mkdir -p "$7/.ssh" && chmod 700 "$7/.ssh" && cp "$6" "$7/.ssh/authorized_keys" && chmod 600 "$7/.ssh/authorized_keys"; fi
      echo "om: no mount namespace - root shell /bin/sh in /tmp/passwd and the key in $7/.ssh until SSH off"
    fi
    shift 7; exec "$@"' sh "$MODE" "$PWF" "$PWG" "$SHF" "$PWORIG" "$AUTHF" "$RH" "$BIN" dropbear -p "$1:$SSH_PORT" -r "$HOSTKEY" -F -s </dev/null >> "$DBLOG" 2>&1 &
  echo $! > "$DBPID"
  sleep 1
  label "$DBLOG"
  if pid_ok "$DBPID" "$DBPAT" >/dev/null; then echo "$1" > "$RUN/ssh.listen"; log "dropbear listening on $1:$SSH_PORT (key only)"
  else log "WARN dropbear did not start - see menu/log/dropbear.log"; fi
}
# connman Wi-Fi back on; the note goes only once connmanctl succeeded (else retried: stop, next boot)
wifi_restore(){
  [ -f "$WIFIOFF" ] || return 0
  if connmanctl enable wifi >/dev/null 2>&1; then rm -f "$WIFIOFF"; log "connman Wi-Fi switched back on"; return 0; fi
  # "enable" also fails when Wi-Fi is already on ("Already enabled"): ask connman for the state
  if wifi_powered; then rm -f "$WIFIOFF"; log "connman Wi-Fi is already on (Powered = True)"; return 0; fi
  log "connmanctl enable wifi failed - will retry"; return 1
}
wifi_powered(){
  connmanctl technologies 2>/dev/null | awk '
    /^\// { w = ($1 == "/net/connman/technology/wifi"); next }
    w && $1 == "Powered" && $3 == "True" { f = 1 }
    END { exit !f }'
}
stop_own_ap(){   # only while OUR wpa_supplicant runs (never on a note in a file); returns 1 when it was ours
  _own=$(own_pids)
  [ -n "$_own" ] || return 0
  for p in $_own; do kill "$p" 2>/dev/null; done
  pid_kill "$DHPID" "$DHPAT"
  fw del -i "$AP_IF" -p udp --dport 67 -j ACCEPT
  ip addr del "$AP_IP/24" dev "$AP_IF" 2>/dev/null   # our address only - never a flush
  rm -f "$WPACONF"
  log "own AP + DHCP stopped"
  return 1
}
up(){
  if net=$(other_ap); then log "AP on air ($net) - SSH listens on it"; echo "$net|shared" > "$NETF"
  elif start_ap; then echo "$AP_SSID|$AP_IP|own" > "$NETF"
  else echo "-|-|none" > "$NETF"; fi
  fw add -i "$AP_IF" -p tcp --dport "$SSH_PORT" -j ACCEPT
  label "$NETF"
}
restore_pw(){
  [ -f "$PWORIG" ] || return 0
  cat "$PWORIG" > /tmp/passwd && cat "$PWORIG.shells" > /tmp/shells && rm -f "$PWORIG" "$PWORIG.shells" && log "restored /tmp/passwd + /tmp/shells"
}
sshon(){ pid_ok "$DBPID" "$DBPAT" >/dev/null; }

CMD=${1:-state}; AP_WAIT=""
case "$CMD" in
  start)
    log "==== om_ssh start ===="
    : > "$RUN/ssh.want"   # wanted until stop: release/reclaim follow the Wi-Fi while this is set
    up
    IFS='|' read -r n i m < "$NETF"
    start_ssh "$i"
    if [ "$m" = none ] && [ "$AP_WAIT" = again ]; then t="SSH not started"; b="CarPlay is bringing up its Wi-Fi - tap SSH again once wireless CarPlay is up"
      # nothing will start it later: not "wanted", so the switch shows off and the next tap starts it
      rm -f "$RUN/ssh.want"
    elif [ "$m" = none ]; then t="SSH waits for Wi-Fi"; b="no access point on air - SSH starts with wireless CarPlay (or add menu/ssh/ap.conf)"
    elif ! sshon; then t="SSH did NOT start"; b="see Owner > Logs: menu/log/om_ssh.log"
    else t="SSH ready"; b="join Wi-Fi '$n', then: ssh -p $SSH_PORT root@$i (key only)"; fi
    log "RESULT: $t - $b"
    OM_POPUP_WAIT=10 sh "$D/om_popup.sh" "$t" "$b" 12000 >/dev/null 2>&1 ;;
  stop)
    pid_kill "$DBPID" "$DBPAT"
    restore_pw
    remove_key
    stop_own_ap
    wifi_restore
    fw del -i "$AP_IF" -p tcp --dport "$SSH_PORT" -j ACCEPT
    rm -f "$NETF" "$RUN/ssh.listen" "$RUN/ssh.want"; log "stopped" ;;
  stop-dropbear)   # late om-menu-off stick at boot: dropbear and its firewall rule only, Wi-Fi left as it is
    pid_kill "$DBPID" "$DBPAT"
    restore_pw
    remove_key
    fw del -i "$AP_IF" -p tcp --dport "$SSH_PORT" -j ACCEPT
    rm -f "$RUN/ssh.listen" "$RUN/ssh.want"; log "dropbear stopped (Wi-Fi untouched)" ;;
  release)   # wireless CarPlay is about to start: hand it the radio, dropbear keeps running
    [ -f "$RUN/ssh.want" ] || exit 0
    stop_own_ap || log "own AP stopped - wlan0 handed to wireless CarPlay"
    echo "-|-|none" > "$NETF" ;;
  reclaim)   # wireless CarPlay started or stopped: follow the AP on air, else ours (if configured)
    [ -f "$RUN/ssh.want" ] || exit 0
    if net=$(other_ap); then echo "$net|shared" > "$NETF"; log "SSH now on the AP on air: $net"
    elif start_ap; then echo "$AP_SSID|$AP_IP|own" > "$NETF"
    else echo "-|-|none" > "$NETF"; fi
    label "$NETF"
    IFS='|' read -r n i m < "$NETF"
    [ "$(cat "$RUN/ssh.listen" 2>/dev/null)" = "$i" ] || start_ssh "$i" ;;   # follow the address
  bootfix)   # at boot (menu-boot, once connmand runs): connman Wi-Fi back on if we left it off
    wifi_restore || exit 1 ;;
  where) if net=$(other_ap); then echo "$net" | tr '|' ' '; elif own_ap_ok; then echo "$AP_SSID $AP_IP"; else echo "- -"; fi ;;
  state) [ -f "$RUN/ssh.want" ] && echo on || echo off ;;
  *) echo "usage: om_ssh.sh start|stop|stop-dropbear|release|reclaim|where|state|bootfix"; exit 1 ;;
esac
exit 0
