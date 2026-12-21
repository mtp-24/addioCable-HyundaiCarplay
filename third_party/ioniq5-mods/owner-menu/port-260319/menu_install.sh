#!/bin/sh
# menu_install.sh [--enable] - install the Owner menu (Kia Sportage 260319 port) on the head unit.
# Run as root ON THE UNIT from the staged directory build_menu.py made (copied to the stick or to
# /tmp over SSH). It only writes /rw_data/om/menu: scripts, icons, the staged QML templates and
# targets.txt. It does not bind anything and does not touch /app or /etc; `--enable` then runs
# `iap2_bridge.sh menu-on` (bind + helper + home screen restart). A token, the star-button
# switches/settings and the SSH files of an earlier install are kept.
set -u
S=$(cd "$(dirname "$0")" && pwd)
OM=/rw_data/om; MENU=$OM/menu; BR=$OM/iap2/iap2_bridge.sh
say(){ echo "[menu-install] $*"; mkdir -p "$MENU/log" 2>/dev/null; echo "[$(date '+%m-%d %H:%M:%S' 2>/dev/null)] install: $*" >> "$MENU/log/menu.log" 2>/dev/null; }
die(){ say "FAILED: $*"; echo "RESULT: FAILED $*"; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root"
SCRIPTS="om_lib.sh om_svc.sh om_handler.sh om_popup.sh om_logs.sh om_runfile.sh om_starkey.sh om_ssh.sh om_canlog.sh om_carplay.sh"
for f in $SCRIPTS targets.txt owner_99.png logs_99.png; do [ -s "$S/$f" ] || die "missing $f next to menu_install.sh"; done
ls "$S"/qml/*.qml >/dev/null 2>&1 || die "no staged QML in $S/qml"
[ -f "$BR" ] || die "addioCable is not installed ($BR missing) - deploy wireless CarPlay first"
grep -q '^menu-on)' "$BR" || die "the installed iap2_bridge.sh has no Owner menu support - deploy the current bundle first"

was_on=0; [ -f "$MENU/enabled" ] && was_on=1
if [ -s /run/om-menu/bound ]; then
  say "the menu is bound now - menu-off first (the new files take over at menu-on)"
  sh "$BR" menu-off >/dev/null 2>&1
fi
mkdir -p "$MENU/log" "$MENU/qml" "$MENU/star" "$MENU/ssh" || die "cannot create $MENU"
chmod 755 "$OM" "$MENU" "$MENU/log" 2>/dev/null; chmod 700 "$MENU/qml" "$MENU/star" "$MENU/ssh" 2>/dev/null
for f in $SCRIPTS; do
  cp "$S/$f" "$MENU/$f.new" && chmod 755 "$MENU/$f.new" && mv -f "$MENU/$f.new" "$MENU/$f" || die "copy $f"
done
rm -f "$MENU"/qml/*.qml "$MENU"/live/*.qml 2>/dev/null
for q in "$S"/qml/*.qml; do ( umask 077; cp "$q" "$MENU/qml/" ) || die "copy $(basename "$q")"; done
cp "$S/targets.txt" "$MENU/targets.txt" && chmod 644 "$MENU/targets.txt"
for i in owner_99.png logs_99.png; do cp "$S/$i" "$MENU/$i" && chmod 644 "$MENU/$i"; done
# optional SSH files (not in the repo): a static dropbear and the owner's public key
[ -s "$S/ssh/dropbearmulti" ] && { cp "$S/ssh/dropbearmulti" "$MENU/ssh/dropbearmulti" && chmod 700 "$MENU/ssh/dropbearmulti"; say "dropbearmulti installed"; }
[ -s "$S/ssh/authorized_keys" ] && { ( umask 077; cp "$S/ssh/authorized_keys" "$MENU/ssh/authorized_keys" ); say "authorized_keys installed"; }
# AppHomeScreen (App::home) reads the icons and the logs; the rest stays root-only
chsmack -a '*' "$MENU" "$MENU/log" "$MENU/owner_99.png" "$MENU/logs_99.png" 2>/dev/null
say "installed $(ls "$MENU"/qml/*.qml | wc -l) staged QML file(s) + scripts in $MENU ($(grep -c '^/' "$MENU/targets.txt") target(s))"

if [ "${1:-}" = --enable ] || [ "$was_on" = 1 ]; then
  say "menu-on ..."
  sh "$BR" menu-on; rc=$?
  [ $rc = 0 ] || die "menu-on failed - see $OM/iap2-bridge-menu-on.log and $MENU/log/menu.log"
  echo "RESULT: DONE Owner menu installed and on"
else
  echo "RESULT: DONE Owner menu installed (off) - turn it on with: sh $BR menu-on"
fi
exit 0
