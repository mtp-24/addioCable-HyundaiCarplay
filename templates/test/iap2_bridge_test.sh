#!/bin/sh
# Desk tests for templates/iap2_bridge.sh.in under busybox sh, without a car.
# Each test pulls the functions it needs out of the template and runs them with stubs.
# Run in a Linux container (the sha cache test needs a bind mount under /app):
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/templates/test/bound.bin":/app/bin/bound \
#     busybox sh /src/templates/test/iap2_bridge_test.sh /src/templates/iap2_bridge.sh.in
set -u
TPL=${1:?template}
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fail=0; ok(){ echo "PASS  $*"; }; bad(){ echo "FAIL  $*"; fail=1; }

# print one function (multi-line `name(){` ... `}` or one-line `name(){ ...; }`)
extract(){
  awk -v n="$1" '
    !p && index($0, n "(){") == 1 { p = 1; print; if ($0 ~ /}[[:space:]]*$/ && $0 !~ /\{[[:space:]]*$/) exit; next }
    p { print; if ($0 ~ /^}/) exit }' "$TPL"
}
need(){ for f in "$@"; do s=$(extract "$f"); [ -n "$s" ] || { echo "FAIL  function $f not found in the template"; exit 1; }; eval "$s"; done; }

# shared stubs
UP=1; LOG=$W/log; : > "$LOG"
L(){ echo "$*" >> "$LOG"; }
alive(){ [ -n "$1" ] && [ -r "/proc/$1/stat" ] && ! awk '{exit ($3 == "Z") ? 0 : 1}' "/proc/$1/stat"; }

# ---------------------------------------------------------------- stop_bridge
need stop_bridge
R=$W/run; mkdir -p "$R" "$W/bin"
printf '#!/bin/sh\nwhile :; do sleep 1; done\n' > "$W/bin/iap2bt"; chmod +x "$W/bin/iap2bt"
cp "$W/bin/iap2bt" "$W/bin/other"
"$W/bin/iap2bt" run "$W/conf" & wk=$!
"$W/bin/iap2bt" dhcpd wlan0 10.42.0.1 & dh=$!
sleep 1; echo "$wk" > "$R/pid"
stop_bridge; sleep 1
alive "$wk" && bad "stop_bridge: worker still running" || ok "stop_bridge stops the worker"
alive "$dh" && ok "stop_bridge spares 'iap2bt dhcpd' (the hotspot's DHCP server)" || bad "stop_bridge killed dhcpd"
[ -e "$R/pid" ] && bad "stop_bridge left the pid file (the keeper would restart the worker)" || ok "stop_bridge removes the pid file first"
# a stale pid file whose pid now belongs to something else
"$W/bin/other" -c /run/iap2bt/wpa_ap.conf & ot=$!
sleep 1; echo "$ot" > "$R/pid"; stop_bridge; sleep 1
alive "$ot" && ok "stop_bridge leaves a reused pid that is not the worker" || bad "stop_bridge killed an unrelated process from a stale pid file"
kill "$dh" "$ot" 2>/dev/null; wait 2>/dev/null

# ---------------------------------------------------------------- boot_cache_save
need durable_set psk_write int_or boot_trial_good boot_trial_bad boot_cache_save
CONF=$W/conf; BOOTC=$W/boot.conf; BOOTAP=$W/boot-ap.conf; TRIAL=$W/boot.trial; echo 2 > "$TRIAL"
BMARK=$W/boot.mark; BSTOCK=$W/boot.stock; echo "armed 1" > "$BMARK"; echo "2 1" > "$BSTOCK"
cat > "$CONF" <<'EOF'
ssid=Test-CarPlay
passphrase=not-a-real-key
channel=6
connect_after_bt=1
connect_early=30
# --- iap2 extra.conf (runtime, not cached in boot.conf) ---
hud_tty=
EOF
cp "$CONF" "$W/conf.before"
boot_cache_save
grep -q '^connect_' "$BOOTC" && bad "boot cache kept the boot-only connect lines" || ok "boot cache drops connect_after_bt / connect_early"
grep -q '^hud_tty' "$BOOTC" && bad "boot cache kept the extra.conf section" || ok "boot cache stops at the extra.conf marker"
grep -q '^channel=6' "$BOOTC" && ok "boot cache keeps the rest" || bad "boot cache lost ordinary settings"
cmp -s "$CONF" "$W/conf.before" && ok "the live config is untouched (restarts keep the car-side connect)" || bad "boot_cache_save changed the live config"
[ "$(cat "$TRIAL")" = 0 ] && ok "a good start resets boot.trial" || bad "boot.trial not reset"
[ "$(cat "$BMARK")" = good ] && [ ! -e "$BSTOCK" ] && ok "a good start marks the boot good and clears the stock-boot count (no stale 'armed' left for the next boot)" || bad "good start: mark=$(cat "$BMARK") stock=$(cat "$BSTOCK" 2>/dev/null)"

# ---------------------------------------------------------------- sha cache
need sha
rm -f /tmp/.iap2sha.* 2>/dev/null
if mkdir -p /app/bin 2>/dev/null && echo one > /app/bin/plain 2>/dev/null; then
  a=$(sha /app/bin/plain); echo two > /app/bin/plain; b=$(sha /app/bin/plain)
  [ -n "$a" ] && [ "$a" = "$b" ] && ok "sha caches /app files across \$(...) subshells" || bad "sha cache did not survive a subshell"
  echo x > "$W/notapp"; c=$(sha "$W/notapp"); echo y > "$W/notapp"; d=$(sha "$W/notapp")
  [ "$c" != "$d" ] && ok "sha does not cache files outside /app" || bad "sha cached a file outside /app"
  if grep -q ' /app/bin/bound ' /proc/mounts; then
    echo first > /app/bin/bound; e=$(sha /app/bin/bound); echo second > /app/bin/bound; f=$(sha /app/bin/bound)
    [ "$e" != "$f" ] && ok "sha skips the cache for a bind-mounted path" || bad "sha cached a bind-mounted path"
  else echo "SKIP  sha bind-mount case (run with -v <file>:/app/bin/bound)"; fi
  echo garbage > "/tmp/.iap2sha.$(printf '%s' /app/bin/plain | tr -c 'A-Za-z0-9' '_')"
  g=$(sha /app/bin/plain); [ ${#g} -eq 64 ] && ok "a corrupt cache entry is ignored" || bad "a corrupt cache entry was returned ($g)"
  rm -f /app/bin/plain /tmp/.iap2sha.*
else echo "SKIP  sha cache tests (/app not writable)"; fi

# ---------------------------------------------------------------- keeper watchdog
need ap_keeper
APLOG=$W/aplog; BLOG=$W/blog; B=$W/kb; mkdir -p "$B"
printf '#!/bin/sh\necho started >> %s\nwhile :; do sleep 1; done\n' "$W/started" > "$B/iap2bt"; chmod +x "$B/iap2bt"
ap_on_air(){ return 0; }; sta_pids(){ :; }; ap_brief(){ echo stub; }
run_keeper(){ rm -f "$W/started"; ap_keeper & kp=$!; sleep "$1"; kill "$kp" 2>/dev/null; wait "$kp" 2>/dev/null; }
# a) stopped on purpose: no pid file -> no restart
rm -f "$R/pid" "$R/bootrun.pid"; run_keeper 11
[ -e "$W/started" ] && bad "keeper restarted a worker that was stopped (no pid file)" || ok "keeper leaves a stopped worker alone"
# b) the worker died: dead pid in the pid file -> restart
sh -c 'exit 0' & dead=$!; wait "$dead"; echo "$dead" > "$R/pid"; run_keeper 11
[ -e "$W/started" ] && ok "keeper restarts a worker that exited (exit 3 after a vbtd restart)" || bad "keeper did not restart a dead worker"
np=$(cat "$R/pid" 2>/dev/null); [ -n "$np" ] && [ "$np" != "$dead" ] && ok "keeper records the new worker's pid" || bad "keeper did not update the pid file"
pkill -f "$B/iap2bt" 2>/dev/null; kill "$np" 2>/dev/null
# c) bootrun still running -> the keeper stays out of its way
sleep 1000 & br=$!; echo "$br" > "$R/bootrun.pid"
sh -c 'exit 0' & dead=$!; wait "$dead"; echo "$dead" > "$R/pid"; run_keeper 11
[ -e "$W/started" ] && bad "keeper restarted the worker while bootrun runs" || ok "keeper waits while bootrun is alive"
kill "$br" 2>/dev/null; wait "$br" 2>/dev/null
# d) a stale bootrun.pid (bootrun gone) must not switch the watchdog off
sh -c 'exit 0' & gone=$!; wait "$gone"; echo "$gone" > "$R/bootrun.pid"; run_keeper 11
[ -e "$W/started" ] && ok "a stale bootrun.pid does not disable the watchdog" || bad "a stale bootrun.pid disabled the watchdog"
pkill -f "$B/iap2bt" 2>/dev/null

# ---------------------------------------------------------------- firmware profile
need select_vbtd_profile
for b in 260128 260820 260319; do
  eval "VBTD_${b}_STOCK_SHA=stock$b VBTD_${b}_PATCHED_SHA=patched$b VBTD_${b}_NPATCH=2"
  for i in 0 1; do eval "VBTD_${b}_P${i}_OFF=${b}0$i VBTD_${b}_P${i}_LEN=$i VBTD_${b}_P${i}_HEX=hex$b$i"; done
done
sha(){ echo "$FAKE"; }
pick(){ VBTD_STOCK_PATH=/x; FAKE=$1; select_vbtd_profile; }
pick stock260319
[ "$VBTD_FW_BUILD/$VBTD_PATCHED_SHA/$VBTD_P1_OFF/$VBTD_P1_HEX" = "260319/patched260319/26031901/hex2603191" ] && ok "260319 stock checksum selects the 260319 patch" || bad "260319 picked $VBTD_FW_BUILD $VBTD_P1_OFF"
pick stock260820
[ "$VBTD_FW_BUILD/$VBTD_P0_HEX" = "260820/hex2608200" ] && ok "260820 still selects its own patch" || bad "260820 picked $VBTD_FW_BUILD"
pick something-else
[ "$VBTD_FW_BUILD/$VBTD_STOCK_SHA" = "260128/stock260128" ] && ok "an unknown checksum falls back to 260128 (later refused by the sha check)" || bad "unknown picked $VBTD_FW_BUILD"
unset VBTD_STOCK_PATH

# ---------------------------------------------------------------- start-up notice auto-confirm
need notice_wanted notice_bind
OM=$W/om; mkdir -p "$OM/iap2"; R=$W/run; mkdir -p "$R"; NOTICE_DIR=$W/sbc
mkdir -p "$NOTICE_DIR/new_qml" "$NOTICE_DIR/qml_eco3.0"
cat > "$NOTICE_DIR/new_qml/Screen_AppStandbyClock_Confirm.qml" <<'Q'
import QtQuick 2.0
Item {
    id: root
    Btn { id: idButtonConfirm; enabled: AppStandbyClockModel.enableBtn }
}
Q
printf 'Item {\n    id: x\n}\n' > "$NOTICE_DIR/qml_eco3.0/Screen_AppStandbyClock_Confirm.qml"   # no Confirm button: must be skipped
: > "$W/mounts"; mount(){ echo "$*" >> "$W/mounts"; }; chsmack(){ :; }
notice_wanted && bad "notice auto-confirm on without its flag" || ok "notice auto-confirm is off by default"
: > "$OM/iap2/notice_confirm"; notice_wanted && ok "the notice_confirm flag turns it on" || bad "flag ignored"
notice_bind
c="$R/notice/new_qml_Screen_AppStandbyClock_Confirm.qml"
grep -q "$c $NOTICE_DIR/new_qml/Screen_AppStandbyClock_Confirm.qml" "$W/mounts" && ok "the Confirm screen copy is bound over the original" || bad "no bind for the Confirm screen: $(cat "$W/mounts")"
grep -q 'qml_eco3.0' "$W/mounts" && bad "bound a screen whose layout differs" || ok "a screen without the Confirm button is left alone"
grep -q 'layout differs' "$LOG" && ok "the skipped screen is logged" || bad "skip not logged"
[ "$(grep -c '^}' "$c")" = 1 ] && tail -n 1 "$c" | grep -q '^}' && ok "the copy keeps one root closing brace, at the end" || bad "copy's root brace is wrong"
o=$(tr -cd '{' < "$c" | wc -c); cl=$(tr -cd '}' < "$c" | wc -c); [ "$o" = "$cl" ] && ok "the copy's braces balance ($o)" || bad "braces unbalanced: $o vs $cl"
grep -q 'idButtonConfirm.btnClicked()' "$c" && grep -q 'id: idButtonConfirm' "$c" && ok "the copy keeps the original button and presses it" || bad "copy content wrong"
cp "$c" "$NOTICE_DIR/new_qml/Screen_AppStandbyClock_Confirm.qml"; : > "$W/mounts"; notice_bind
grep -q 'new_qml' "$W/mounts" && bad "re-edited a screen that already carries the overlay" || ok "a screen already carrying the overlay is not edited twice"
# a last line of "}}" must not pass as the root brace (it would bind an unbalanced copy)
printf 'Item {\n    Btn { id: idButtonConfirm; enabled: AppStandbyClockModel.enableBtn\n}}\n' > "$NOTICE_DIR/qml_eco3.0/Screen_AppStandbyClock_Confirm_Profile.qml"
: > "$W/mounts"; notice_bind
grep -q 'Confirm_Profile' "$W/mounts" && bad "bound a screen whose last line is '}}'" || ok "a last line other than a lone '}' is refused"
# passes the layout guards but the edited copy would not balance (a "{" inside a string): refused by the balance check
rm -f "$NOTICE_DIR/qml_eco3.0/Screen_AppStandbyClock_Confirm_Profile.qml"
printf 'Item {\n    Text { text: "{" }\n    Btn { id: idButtonConfirm; enabled: AppStandbyClockModel.enableBtn }\n}\n' > "$NOTICE_DIR/qml_eco3.0/Screen_AppStandbyClock_Confirm.qml"
: > "$W/mounts"; notice_bind
grep -q 'qml_eco3.0' "$W/mounts" && bad "bound an unbalanced copy" || ok "an edited copy that does not balance is not bound"
[ -e "$R/notice/qml_eco3.0_Screen_AppStandbyClock_Confirm.qml" ] && bad "left the unbalanced copy behind" || ok "the unbalanced copy is removed"
# a failed bind leaves no copy (so notice_unbind never treats someone else's bind as ours)
printf 'Item {\n    Btn { id: idButtonConfirm; enabled: AppStandbyClockModel.enableBtn }\n}\n' > "$NOTICE_DIR/qml_eco3.0/Screen_AppStandbyClock_Confirm.qml"
mount(){ return 1; }; notice_bind; mount(){ echo "$*" >> "$W/mounts"; }
[ -e "$R/notice/qml_eco3.0_Screen_AppStandbyClock_Confirm.qml" ] && bad "a failed bind left its copy" || ok "a failed bind removes its copy"
# notice_unbind only removes our own binds
need notice_unbind
: > "$W/umounts"; umount(){ echo "$*" >> "$W/umounts"; }; grep(){ case "$*" in *"/proc/mounts"*) return 0;; esac; command grep "$@"; }
rm -rf "$R/notice"; notice_unbind
[ -s "$W/umounts" ] && bad "notice_unbind unmounted a bind that is not ours" || ok "notice_unbind leaves other binds (e.g. NDG's) alone"
mkdir -p "$R/notice"; : > "$R/notice/new_qml_Screen_AppStandbyClock_Confirm.qml"; notice_unbind
command grep -q 'new_qml/Screen_AppStandbyClock_Confirm.qml' "$W/umounts" && [ ! -e "$R/notice/new_qml_Screen_AppStandbyClock_Confirm.qml" ] && ok "notice_unbind removes our own bind and copy" || bad "notice_unbind missed our bind: $(cat "$W/umounts")"
unset -f umount grep
unset -f mount chsmack

# ---------------------------------------------------------------- cluster compass filter boot step
need hudshim_dlt_ok
D128=f40763fb5019fe36bc2f42dc3c706e690776ee0fcb199d7bb012943986f02325
D820=476a413decce0430a6a81e53ec4c375ee34532d6ccbfdcb60e59aebedf4ba144
D319=c761a3fdfb256554e39ae0e24d3374275d89747f6d17940dc7ad7a62c99d14da
# a bundle built without the filter carries empty HUDSHIM_DLT_* values: the literals must still work
HUDSHIM_DLT_SHA=""; HUDSHIM_DLT_260820_SHA=""; HUDSHIM_DLT_260319_SHA=""
for v in 260128:$D128 260820:$D820 260319:$D319; do
  hudshim_dlt_ok "${v#*:}" && ok "hudshim_dlt_ok accepts the ${v%%:*} libdlt" || bad "hudshim_dlt_ok refused the ${v%%:*} libdlt"
done
hudshim_dlt_ok 0000000000000000000000000000000000000000000000000000000000000000 && bad "hudshim_dlt_ok accepted an unknown libdlt" || ok "hudshim_dlt_ok refuses an unknown libdlt"
hudshim_dlt_ok "" && bad "hudshim_dlt_ok accepted an empty sha (all build values empty)" || ok "hudshim_dlt_ok refuses an empty sha"
hudshim_dlt_ok && bad "hudshim_dlt_ok accepted no argument" || ok "hudshim_dlt_ok refuses no argument"
HUDSHIM_DLT_260319_SHA=fromhudshiminc
hudshim_dlt_ok fromhudshiminc && ok "hudshim_dlt_ok accepts the hash carried in hudshim.inc (HUDSHIM_DLT_260319_SHA)" || bad "HUDSHIM_DLT_260319_SHA ignored"
unset HUDSHIM_DLT_260319_SHA
hudshim_dlt_ok "" && bad "an unset HUDSHIM_DLT_260319_SHA lets an empty sha through" || ok "an unset HUDSHIM_DLT_260319_SHA does not match an empty sha"
HUDSHIM_DLT_260319_SHA=""

need mm_pid unbind_dlt hudshim_trial_set hudshim_armed hudshim_early hudshim_wait
OM=$W/hom; R=$W/hrun; DLT=$W/usr/libdlt.so.2.17.0; HUDSHIMLOG=$R/hud-shim.log
HUDSHIM_REAL=$W/mm/libdlt.real.so; HUDSHIM_SHA=shimsha; mkdir -p "$W/usr"
# sha stub: each fake library holds its "sha" as its first line
sha(){ [ -f "$1" ] && head -n 1 "$1"; }
chsmack(){ echo "$*" >> "$W/smack"; }
mount(){ echo "$*" >> "$W/mounts"; }
umount(){ echo "$*" >> "$W/umounts"; return 1; }
setsid(){ echo "$*" > "$W/setsid"; }
# micommanager_userspace runs (pid 4242) from the APPEAR-th pidof call until the GONE-th; $W/pc counts calls
pidof(){ n=$(cat "$W/pc" 2>/dev/null); n=${n:-0}; echo $((n+1)) > "$W/pc"; [ "$n" -ge "${APPEAR:-999999}" ] && [ "$n" -lt "${GONE:-999999}" ] && echo 4242; return 0; }
# /proc/<pid>/maps of the fake micommanager lists the copy only when $W/mapped exists
grep(){ case "$*" in *"/proc/"*"/maps"*) [ -f "$W/mapped" ];; *) command grep "$@";; esac; }
# sleep returns at once; $W/sleeps records each delay, AT15 runs during the 15 s confirmation sleep
sleep(){ echo "$1" >> "$W/sleeps"; [ "$1" = 15 ] && [ -n "${AT15:-}" ] && eval "$AT15"; return 0; }
polls(){ command grep -cx '0.25' "$W/sleeps" 2>/dev/null; }
hs_reset(){
  rm -rf "$OM" "$R" "$W/mm"; mkdir -p "$OM/iap2" "$R" "$W/mm"
  : > "$OM/iap2/autostart"; echo "$D319" > "$DLT"; echo shimsha > "$W/mm/libhudshim.so"
  : > "$W/mounts"; : > "$W/umounts"; : > "$W/sleeps"; : > "$W/smack"; rm -f "$W/setsid" "$W/mapped"; : > "$LOG"
  echo 0 > "$W/pc"; APPEAR=999999; GONE=999999; AT15=""
}
hs_run(){ hudshim_early; wait 2>/dev/null; }
bound(){ command grep -q -- "--bind $W/mm/libhudshim.so $DLT" "$W/mounts"; }
stock(){ ! [ -s "$W/mounts" ] && ! [ -e "$W/setsid" ]; }

hs_reset; HUDSHIM_SHA=""; hs_run; HUDSHIM_SHA=shimsha
stock && [ ! -e "$OM/iap2/hudshim.trial" ] && command grep -q 'no libhudshim' "$LOG" && ok "hudshim_early: a build without libhudshim does nothing" || bad "hudshim_early acted without HUDSHIM_SHA"
hs_reset; rm -f "$OM/iap2/autostart"; hs_run
stock && [ ! -e "$OM/iap2/hudshim.trial" ] && command grep -q 'autostart off' "$LOG" && ok "hudshim_early: autostart off leaves stock" || bad "hudshim_early bound with autostart off"
hs_reset; rm -f "$OM/iap2/autostart"; : > "$OM/iap2/once"; hs_run
bound && ok "hudshim_early: the one-shot 'once' flag counts as autostart" || bad "hudshim_early ignored the once flag: $(cat "$LOG")"
hs_reset; : > "$OM/iap2/nohudshim"; hs_run
stock && [ ! -e "$OM/iap2/hudshim.trial" ] && command grep -q 'nohudshim' "$LOG" && ok "hudshim_early: the nohudshim flag leaves stock" || bad "hudshim_early bound despite nohudshim"
hs_reset; : > "$OM/iap2/wiredboot"; hs_run
stock && [ ! -e "$OM/iap2/hudshim.trial" ] && command grep -q 'wiredboot' "$LOG" && ok "hudshim_early: wiredboot leaves stock" || bad "hudshim_early bound on a wiredboot"
hs_reset; APPEAR=0; hs_run
stock && [ ! -e "$OM/iap2/hudshim.trial" ] && command grep -q 'already running (pid 4242) - too late' "$LOG" && ok "hudshim_early: micommanager already running leaves stock (too late)" || bad "hudshim_early bound while micommanager runs"

# trial counter: +1 on every armed boot, stock from the third boot until bootrun's boot_check resets it
hs_reset; hs_run
[ "$(cat "$OM/iap2/hudshim.trial")" = 1 ] && bound && ok "hudshim_early: the first armed boot binds and sets hudshim.trial to 1" || bad "first boot: trial=$(cat "$OM/iap2/hudshim.trial" 2>/dev/null)"
: > "$W/mounts"; rm -f "$W/setsid"; hs_run
[ "$(cat "$OM/iap2/hudshim.trial")" = 2 ] && bound && ok "hudshim_early: an incomplete boot is counted (hudshim.trial 2) and the filter is tried again" || bad "second boot: trial=$(cat "$OM/iap2/hudshim.trial" 2>/dev/null)"
: > "$W/mounts"; rm -f "$W/setsid"; : > "$LOG"; hs_run
stock && [ "$(cat "$OM/iap2/hudshim.trial")" = 2 ] && command grep -q 'the last 2 boots' "$LOG" && command grep -q 'until deploy, hudshim-on or enable-ap re-arms it' "$LOG" && ok "hudshim_early: after 2 incomplete boots it leaves stock and does not bind (log names what re-arms it)" || bad "trial>=2 still bound: $(cat "$LOG")"
echo 7 > "$OM/iap2/hudshim.trial"; hs_run
stock && [ "$(cat "$OM/iap2/hudshim.trial")" = 7 ] && ok "hudshim_early: a trial count above 2 also leaves stock" || bad "trial 7 bound"
echo junk > "$OM/iap2/hudshim.trial"; : > "$W/mounts"; : > "$LOG"; hs_run
stock && [ "$(cat "$OM/iap2/hudshim.trial")" = junk ] && command grep -q "unreadable hudshim.trial ('junk') - counted as 2" "$LOG" && ok "hudshim_early: a garbled hudshim.trial counts as 2 (stock, logged)" || bad "garbled trial: $(cat "$OM/iap2/hudshim.trial") $(cat "$LOG")"
: > "$OM/iap2/hudshim.trial"; hs_run
stock && ok "hudshim_early: an empty hudshim.trial (write cut by a power loss) counts as 2" || bad "empty trial bound"

hs_reset; echo deadbeef > "$DLT"; hs_run
stock && command grep -q 'unsupported libdlt sha (deadbeef)' "$LOG" && ok "hudshim_early: an unsupported libdlt is not bound, and is logged" || bad "unsupported libdlt: $(cat "$LOG")"
[ ! -e "$OM/iap2/hudshim.trial" ] && ok "hudshim_early: an unsupported libdlt does not count as a trial" || bad "unsupported libdlt counted: trial=$(cat "$OM/iap2/hudshim.trial")"
hs_reset; rm -f "$DLT"; hs_run
stock && command grep -q 'unsupported libdlt sha (none)' "$LOG" && ok "hudshim_early: a missing libdlt is not bound" || bad "missing libdlt: $(cat "$LOG")"
for b in $D128 $D820; do
  hs_reset; echo "$b" > "$DLT"; hs_run
  bound && ok "hudshim_early: binds on the ${b%%${b#????????}}... libdlt as before" || bad "hudshim_early refused ${b%%${b#????????}}"
done

hs_reset; hs_run
[ "$(sha "$HUDSHIM_REAL")" = "$D319" ] && bound && ok "hudshim_early: copies the genuine libdlt to libdlt.real.so when missing" || bad "copy not made: $(sha "$HUDSHIM_REAL")"
hs_reset; echo "$D820" > "$HUDSHIM_REAL"; hs_run
[ "$(sha "$HUDSHIM_REAL")" = "$D319" ] && bound && ok "hudshim_early: replaces a libdlt.real.so from other firmware (after an update)" || bad "stale copy kept: $(sha "$HUDSHIM_REAL")"
hs_reset; echo "$D319" > "$HUDSHIM_REAL"; cp(){ echo "cp $*" >> "$W/cps"; return 1; }; rm -f "$W/cps"; hs_run; unset -f cp
[ ! -e "$W/cps" ] && bound && ok "hudshim_early: an up-to-date copy is not copied again" || bad "copied an up-to-date libdlt.real.so"
hs_reset; cp(){ return 1; }; hs_run; unset -f cp
stock && command grep -q 'sha check failed' "$LOG" && ok "hudshim_early: a failed copy of libdlt means no bind" || bad "bound without a good copy: $(cat "$LOG")"
[ ! -e "$OM/iap2/hudshim.trial" ] && ok "hudshim_early: a failed sha check does not count as a trial" || bad "sha-check failure counted: trial=$(cat "$OM/iap2/hudshim.trial")"
hs_reset; echo notourshim > "$W/mm/libhudshim.so"; hs_run
stock && command grep -q 'shim notourshim' "$LOG" && ok "hudshim_early: a libhudshim.so with the wrong sha is not bound" || bad "bound a wrong shim: $(cat "$LOG")"
echo 1 > "$OM/iap2/hudshim.trial"; hs_run
[ "$(cat "$OM/iap2/hudshim.trial")" = 1 ] && ok "hudshim_early: a refused shim leaves an existing trial count unchanged" || bad "refused shim changed trial to $(cat "$OM/iap2/hudshim.trial")"
hs_reset; rm -f "$W/mm/libhudshim.so"; hs_run
stock && command grep -q 'shim none' "$LOG" && ok "hudshim_early: a missing libhudshim.so is not bound" || bad "missing shim: $(cat "$LOG")"

hs_reset; : > "$R/hudshim.off"; mount(){ echo "$*" >> "$W/mounts"; return 1; }; hs_run; mount(){ echo "$*" >> "$W/mounts"; }
[ ! -e "$W/setsid" ] && command grep -q 'bind FAILED - left stock' "$LOG" && ok "hudshim_early: a failed bind is logged and no waiter is started" || bad "bind failure: $(cat "$LOG")"
[ "$(cat "$OM/iap2/hudshim.trial" 2>/dev/null)" = 1 ] && ok "hudshim_early: the trial is counted right before the bind (a refused bind counts)" || bad "bind attempt not counted: trial=$(cat "$OM/iap2/hudshim.trial" 2>/dev/null)"
# a counter that cannot be written means no bind (the 2-boot fallback could not work)
hs_reset; hudshim_trial_set(){ return 1; }; hs_run; need hudshim_trial_set
stock && command grep -q 'cannot write hudshim.trial - left stock' "$LOG" && ok "hudshim_early: a failed hudshim.trial write leaves stock (no bind, logged)" || bad "bound without a counter: $(cat "$LOG")"
# both mm files get mode 755 and SMACK label _ again before every bind
hs_reset; echo "$D319" > "$HUDSHIM_REAL"; chmod 600 "$HUDSHIM_REAL" "$W/mm/libhudshim.so"; hs_run
[ "$(stat -c %a "$HUDSHIM_REAL")/$(stat -c %a "$W/mm/libhudshim.so")" = 755/755 ] && bound && ok "hudshim_early: re-asserts mode 755 on libdlt.real.so and libhudshim.so" || bad "modes: $(stat -c %a "$HUDSHIM_REAL") $(stat -c %a "$W/mm/libhudshim.so")"
command grep -qx -- "-a _ $HUDSHIM_REAL $W/mm/libhudshim.so" "$W/smack" && ok "hudshim_early: re-asserts SMACK label _ on both mm files" || bad "smack: $(cat "$W/smack")"
# the counter is written (and flushed) before mount runs (a hang or reset during the bind is still counted)
hs_reset; mount(){ echo "$*" >> "$W/mounts"; cat "$OM/iap2/hudshim.trial" > "$W/trial_at_mount"; }; hs_run; mount(){ echo "$*" >> "$W/mounts"; }
[ "$(cat "$W/trial_at_mount" 2>/dev/null)" = 1 ] && ok "hudshim_early: hudshim.trial is already 1 when mount --bind runs" || bad "trial at mount: '$(cat "$W/trial_at_mount" 2>/dev/null)'"

hs_reset; : > "$R/hudshim.off"; hs_run
bound && ok "hudshim_early: binds libhudshim.so over the stock libdlt" || bad "no bind: $(cat "$W/mounts")"
[ "$(cat "$W/setsid" 2>/dev/null)" = "sh $0 hudshimwait" ] && ok "hudshim_early: starts the hudshimwait waiter after the bind" || bad "waiter: '$(cat "$W/setsid" 2>/dev/null)'"
[ ! -e "$R/hudshim.off" ] && ok "hudshim_early: clears a leftover hudshim.off kill switch" || bad "hudshim.off left set"
[ -e "$HUDSHIMLOG" ] && command grep -q 'shim bound over' "$LOG" && ok "hudshim_early: creates the shim log and logs the bind" || bad "no shim log / bind line"
# a bind left over from an earlier run is removed before the stock libdlt is hashed
hs_reset; grep(){ case "$*" in *"/proc/"*"/maps"*) [ -f "$W/mapped" ];; *" $DLT "*/proc/mounts*) return 0;; *) command grep "$@";; esac; }; hs_run
grep(){ case "$*" in *"/proc/"*"/maps"*) [ -f "$W/mapped" ];; *) command grep "$@";; esac; }
command grep -q -- "-l $DLT" "$W/umounts" && bound && ok "hudshim_early: removes a stale bind over libdlt before hashing it" || bad "stale bind not removed: $(cat "$W/umounts")"

# hudshim_trial_set: hudshim.trial.new written with dd conv=fsync, then renamed (old or new value survives)
hs_reset; echo 0 > "$OM/iap2/hudshim.trial"; i0=$(ls -i "$OM/iap2/hudshim.trial" | awk '{print $1}')
hudshim_trial_set 1 && [ "$(cat "$OM/iap2/hudshim.trial")" = 1 ] && ok "hudshim_trial_set writes the counter (dd conv=fsync)" || bad "hudshim_trial_set did not write"
[ "$(ls -i "$OM/iap2/hudshim.trial" | awk '{print $1}')" != "$i0" ] && [ ! -e "$OM/iap2/hudshim.trial.new" ] && ok "hudshim_trial_set replaces the counter by rename and leaves no .new" || bad "counter rewritten in place or .new left"
dd(){ echo "dd $*" >> "$W/dds"; command dd "$@"; }; rm -f "$W/dds"; hudshim_trial_set 2; unset -f dd
command grep -q "of=$OM/iap2/hudshim.trial.new conv=fsync" "$W/dds" && ok "hudshim_trial_set fsyncs hudshim.trial.new before the rename" || bad "dd args: $(cat "$W/dds")"
mv(){ return 1; }; hudshim_trial_set 3 && bad "hudshim_trial_set reported success when the rename failed" || ok "hudshim_trial_set fails when the rename fails"; unset -f mv
[ "$(cat "$OM/iap2/hudshim.trial")" = 2 ] && [ ! -e "$OM/iap2/hudshim.trial.new" ] && ok "a failed rename keeps the old value and removes hudshim.trial.new" || bad "failed rename: $(cat "$OM/iap2/hudshim.trial") $(ls "$OM/iap2")"
dd(){ return 1; }; sync(){ command sleep 2; echo synced > "$W/syncs"; }; rm -f "$W/syncs"
t0=$(date +%s); hudshim_trial_set 4; rc=$?; t1=$(date +%s)
[ "$rc" = 0 ] && [ "$(cat "$OM/iap2/hudshim.trial")" = 4 ] && [ ! -e "$OM/iap2/hudshim.trial.new" ] && ok "hudshim_trial_set falls back to a plain write + rename when dd fails" || bad "dd fallback: rc=$rc $(cat "$OM/iap2/hudshim.trial")"
[ $((t1 - t0)) -le 1 ] && ok "hudshim_trial_set's fallback does not wait for sync" || bad "fallback blocked $((t1 - t0)) s on sync"
command sleep 5; [ -e "$W/syncs" ] && ok "hudshim_trial_set's fallback syncs in the background" || bad "fallback never synced"
unset -f sync
OM=$W/nonexistent; hudshim_trial_set 5 && bad "hudshim_trial_set reported success on an unwritable path" || ok "hudshim_trial_set fails when the counter cannot be written"
OM=$W/hom; unset -f dd

# hudshim_wait: polls every 0.25 s, gives up 40 polls after micommanager appears or after 240 polls
hs_reset; echo 1 > "$OM/iap2/hudshim.trial"; : > "$W/mapped"; APPEAR=3; hudshim_wait
command grep -q -- "-l $DLT" "$W/umounts" && command grep -q 'ON - micommanager_userspace pid 4242 mapped the shim' "$LOG" && ok "hudshim_wait: removes the bind once micommanager has mapped the shim" || bad "wait/mapped: $(cat "$LOG")"
[ "$(polls)" = 3 ] && ok "hudshim_wait: stops polling as soon as the shim is mapped" || bad "polled $(polls) times"
command grep -qx 15 "$W/sleeps" && [ "$(cat "$OM/iap2/hudshim.trial")" = 0 ] && command grep -q 'confirmed - pid 4242 still runs with the shim after 15 s, hudshim.trial reset to 0' "$LOG" && ok "hudshim_wait: re-arms hudshim.trial once micommanager still runs with the shim 15 s later" || bad "waiter confirm: trial=$(cat "$OM/iap2/hudshim.trial") $(cat "$LOG")"
# the confirmation reads /proc/<pid>/maps of the pid that mapped the shim; pidof is not consulted
hs_reset; echo 1 > "$OM/iap2/hudshim.trial"; : > "$W/mapped"; APPEAR=3; GONE=4; hudshim_wait
[ "$(cat "$OM/iap2/hudshim.trial")" = 0 ] && ok "hudshim_wait: confirms from /proc/<pid>/maps alone (a pidof miss does not block it)" || bad "confirm needed pidof: trial=$(cat "$OM/iap2/hudshim.trial") $(cat "$LOG")"
hs_reset; echo 1 > "$OM/iap2/hudshim.trial"; : > "$W/mapped"; APPEAR=3; GONE=4; AT15='rm -f "$W/mapped"'; hudshim_wait
[ "$(cat "$OM/iap2/hudshim.trial")" = 1 ] && command grep -q "pid 4242 did not stay up with the shim for 15 s (now '') - hudshim.trial kept" "$LOG" && ok "hudshim_wait: micommanager gone after 15 s (no maps) -> hudshim.trial kept" || bad "gone at confirm: trial=$(cat "$OM/iap2/hudshim.trial") $(cat "$LOG")"
hs_reset; echo 1 > "$OM/iap2/hudshim.trial"; : > "$W/mapped"; APPEAR=3; AT15='rm -f "$W/mapped"'; hudshim_wait
[ "$(cat "$OM/iap2/hudshim.trial")" = 1 ] && command grep -q 'did not stay up with the shim' "$LOG" && ok "hudshim_wait: shim no longer mapped after 15 s -> hudshim.trial kept" || bad "unmapped at confirm: trial=$(cat "$OM/iap2/hudshim.trial")"
hs_reset; echo 1 > "$OM/iap2/hudshim.trial"; : > "$W/mapped"; APPEAR=3; hudshim_trial_set(){ return 1; }; hudshim_wait; need hudshim_trial_set
command grep -q 'confirmed after 15 s but hudshim.trial could not be written' "$LOG" && ok "hudshim_wait: a failed counter write at confirmation is logged" || bad "confirm write failure not logged: $(cat "$LOG")"
hs_reset; echo 1 > "$OM/iap2/hudshim.trial"; APPEAR=5; hudshim_wait
command grep -q -- "-l $DLT" "$W/umounts" && command grep -q "pid '4242') did not map the shim in time - bind removed, stock" "$LOG" && ok "hudshim_wait: micommanager that never maps the shim -> bind removed, stock" || bad "wait/never mapped: $(cat "$LOG")"
[ "$(polls)" = 44 ] && ok "hudshim_wait: gives up 40 polls (10 s) after micommanager appears" || bad "never-mapped polls: $(polls)"
[ "$(cat "$OM/iap2/hudshim.trial")" = 1 ] && ! command grep -qx 15 "$W/sleeps" && ok "hudshim_wait: no confirmation (counter kept) when the shim never mapped" || bad "never mapped touched the counter"
hs_reset; hudshim_wait
command grep -q -- "-l $DLT" "$W/umounts" && command grep -q "pid '') did not map the shim in time" "$LOG" && ok "hudshim_wait: micommanager never starting -> bind removed, stock" || bad "wait/never started: $(cat "$LOG")"
[ "$(polls)" = 240 ] && ok "hudshim_wait: gives up after 240 polls (60 s) without micommanager" || bad "never-started polls: $(polls)"
hs_reset; APPEAR=2; GONE=5; hudshim_wait
command grep -q -- "-l $DLT" "$W/umounts" && command grep -q 'pid 4242 exited before mapping the shim - bind removed, stock' "$LOG" && [ "$(polls)" = 5 ] && ok "hudshim_wait: micommanager exiting before it maps the shim -> bind removed at once" || bad "exit before map: polls=$(polls) $(cat "$LOG")"
# unbind_dlt peels stacked binds but stops after 12
umount(){ echo "$*" >> "$W/umounts"; return 0; }; : > "$W/umounts"; unbind_dlt
[ "$(command grep -c . "$W/umounts")" = 12 ] && ok "unbind_dlt removes stacked binds and stops after 12" || bad "unbind_dlt ran $(command grep -c . "$W/umounts") times"

# good boot: bootrun re-arms the counter only when micommanager really loaded the shim
need hudshim_loaded hudshim_trial_reset
hs_reset; echo 2 > "$OM/iap2/hudshim.trial"; : > "$W/mapped"; APPEAR=0; hudshim_trial_reset
[ "$(cat "$OM/iap2/hudshim.trial")" = 0 ] && ok "hudshim_trial_reset: a boot with the shim loaded resets hudshim.trial" || bad "loaded boot kept trial $(cat "$OM/iap2/hudshim.trial")"
hs_reset; echo 2 > "$OM/iap2/hudshim.trial"; APPEAR=0; hudshim_trial_reset
[ "$(cat "$OM/iap2/hudshim.trial")" = 2 ] && command grep -q 'kept at 2' "$LOG" && ok "hudshim_trial_reset: a good boot left stock by the counter does not re-arm it (logged)" || bad "stock boot re-armed: trial=$(cat "$OM/iap2/hudshim.trial")"
hs_reset; echo 1 > "$OM/iap2/hudshim.trial"; : > "$W/mapped"; hudshim_trial_reset
[ "$(cat "$OM/iap2/hudshim.trial")" = 1 ] && ok "hudshim_trial_reset: no micommanager running -> counter kept" || bad "reset without micommanager"
hs_reset; : > "$W/mapped"; APPEAR=0; hudshim_trial_reset
[ ! -e "$OM/iap2/hudshim.trial" ] && ok "hudshim_trial_reset: does not create hudshim.trial when the filter was never armed" || bad "created hudshim.trial"
hs_reset; echo 0 > "$OM/iap2/hudshim.trial"; : > "$W/mapped"; APPEAR=0; hudshim_trial_set(){ echo called > "$W/tset"; }; rm -f "$W/tset"; hudshim_trial_reset; need hudshim_trial_set
[ ! -e "$W/tset" ] && ok "hudshim_trial_reset: does not rewrite a counter that is already 0" || bad "rewrote hudshim.trial=0"
for off in nohudshim wiredboot autostart sha; do
  hs_reset; echo 1 > "$OM/iap2/hudshim.trial"; APPEAR=0
  case $off in autostart) rm -f "$OM/iap2/autostart";; sha) HUDSHIM_SHA="";; *) : > "$OM/iap2/$off";; esac
  hudshim_trial_reset; HUDSHIM_SHA=shimsha
  [ "$(cat "$OM/iap2/hudshim.trial")" = 1 ] && ! command grep -q 'not loaded' "$LOG" && ok "hudshim_trial_reset: filter off on purpose ($off) -> counter kept, no 'not loaded' line" || bad "intentional off ($off): $(cat "$LOG")"
done
# full cycle: 2 bound-but-never-loaded boots -> stock boot that comes up -> still stock next boot
hs_reset; rm -f "$W/mapped"
hs_run; echo 0 > "$W/pc"; hudshim_trial_reset
hs_run; echo 0 > "$W/pc"; hudshim_trial_reset
: > "$W/mounts"; rm -f "$W/setsid"; hs_run; APPEAR=0; hudshim_trial_reset; APPEAR=999999; echo 0 > "$W/pc"
: > "$W/mounts"; hs_run
stock && [ "$(cat "$OM/iap2/hudshim.trial")" = 2 ] && ok "hudshim_early: after the fallback a good stock boot keeps the filter off" || bad "fallback re-armed itself: trial=$(cat "$OM/iap2/hudshim.trial") mounts=$(cat "$W/mounts")"
bc=$(awk '/^  if boot_check; then$/{p=1} p{print} p && /^  else$/{exit}' "$TPL")
echo "$bc" | command grep -q '^    hudshim_trial_reset$' && ! echo "$bc" | command grep -q 'echo 0 > "$OM/iap2/hudshim.trial"' && ok "bootrun's good-boot branch uses hudshim_trial_reset (no unconditional reset)" || bad "bootrun still resets hudshim.trial unconditionally"
unset -f mount umount setsid pidof grep sleep chsmack

# hudshimearly branch: empties its log, never waits for sync (micommanager starts right after the unit)
heb=$(awk '/^hudshimearly\)$/{p=1; next} p && /^  ;;$/{exit} p' "$TPL")
if [ -n "$heb" ]; then
  rm -f "$W/synced"; mkdir -p "$W/heo"; echo old-run > "$W/heo/iap2-hudshim.log"
  t0=$(date +%s)
  ( OM=$W/heo; hudshim_early(){ echo this-run >> "$LOG"; }; sync(){ command sleep 2; echo done > "$W/synced"; }; eval "$heb" ) > /dev/null 2>&1
  t1=$(date +%s)
  [ $((t1 - t0)) -le 1 ] && ok "hudshimearly: returns without waiting for sync" || bad "hudshimearly blocked $((t1 - t0)) s on sync"
  [ "$(cat "$W/heo/iap2-hudshim.log")" = this-run ] && ok "hudshimearly: starts a fresh iap2-hudshim.log each boot" || bad "log: $(cat "$W/heo/iap2-hudshim.log")"
  command sleep 5; [ -e "$W/synced" ] && ok "hudshimearly: still syncs, in the background" || bad "hudshimearly never ran sync"
else bad "hudshimearly branch not found"; fi

# the early unit: ordering only, before micom, skipped unless autostart or once (systemd 225 '|' = OR)
UNIT=$(dirname "$TPL")/../build/iap2-bridge/out/om-hudshim-early.service
if [ -f "$UNIT" ]; then
  command grep -q '^ConditionPathExists=/rw_data/om/iap2/autostart' "$UNIT" && bad "unit requires autostart outright (a once-only boot would skip the filter)" || ok "om-hudshim-early.service does not require autostart outright"
  for c in '|/rw_data/om/iap2/autostart' '|/rw_data/om/iap2/once' '!/rw_data/om/iap2/nohudshim' '!/rw_data/om/iap2/wiredboot' '/rw_data/om/mm/libhudshim.so'; do
    command grep -qx "ConditionPathExists=$c" "$UNIT" && ok "om-hudshim-early.service keeps ConditionPathExists=$c" || bad "unit lost ConditionPathExists=$c"
  done
  command grep -qx 'ExecStart=/bin/sh /rw_data/om/iap2/iap2_bridge.sh hudshimearly' "$UNIT" && ok "om-hudshim-early.service runs hudshimearly" || bad "unit ExecStart changed"
  for l in 'Before=dbus-com.lge.car.micom.service' 'DefaultDependencies=no' 'Type=oneshot' 'RemainAfterExit=yes'; do
    command grep -qx "$l" "$UNIT" && ok "om-hudshim-early.service has $l" || bad "unit lacks $l"
  done
  command grep -qE '^(Requires|BindsTo|Requisite|PartOf)=.*micom' "$UNIT" && bad "unit has a hard dependency on micom (a failure would stop micommanager)" || ok "om-hudshim-early.service has no Requires=/BindsTo= on micom"
else echo "SKIP  om-hudshim-early.service checks (unit not found at $UNIT)"; fi

# payload.sh stage_lib: libraries micommanager may have mapped are replaced by rename, never rewritten
PAY=$(dirname "$TPL")/../usb-control/payload.sh
if [ -f "$PAY" ]; then
  command grep -qE '^[[:space:]]+(if mkdir -p /rw_data/om/mm.*&& )?cp [^ ]+ /rw_data/om/mm/' "$PAY" && bad "payload.sh still copies into /rw_data/om/mm in place" || ok "payload.sh stages mm/ libraries only through stage_lib"
fi
sl=$([ -f "$PAY" ] && awk '/^stage_lib\(\) \{$/{p=1} p{print} p && /^}$/{exit}' "$PAY")
if [ -f "$PAY" ] && [ -z "$sl" ]; then bad "stage_lib not found in payload.sh"
elif [ -f "$PAY" ]; then
  eval "$sl"
  S=$W/stage; rm -rf "$S"; mkdir -p "$S"; echo v1 > "$S/src"
  stage_lib "$S/src" "$S/dst" && [ "$(cat "$S/dst")" = v1 ] && ok "stage_lib copies a missing library" || bad "stage_lib did not copy"
  i1=$(ls -i "$S/dst" | awk '{print $1}'); stage_lib "$S/src" "$S/dst"; i2=$(ls -i "$S/dst" | awk '{print $1}')
  [ "$i1" = "$i2" ] && ok "stage_lib leaves an identical library untouched (same inode)" || bad "stage_lib rewrote an identical library"
  echo v2 > "$S/src"; [ -e "$S/dst" ] || : > "$S/dst"; exec 9< "$S/dst"; stage_lib "$S/src" "$S/dst"; i3=$(ls -i "$S/dst" | awk '{print $1}')
  [ "$(cat "$S/dst")" = v2 ] && [ "$i3" != "$i1" ] && [ "$(cat <&9)" = v1 ] && ok "stage_lib replaces a changed library by rename (an open/mapped copy keeps its old content)" || bad "stage_lib rewrote in place"
  exec 9<&-
  [ ! -e "$S/dst.new" ] && ok "stage_lib leaves no .new file behind" || bad "stage_lib left dst.new"
  echo v3 > "$S/src"; cp(){ return 1; }; stage_lib "$S/src" "$S/dst" && bad "stage_lib reported success after a failed copy" || ok "stage_lib fails when the copy fails"; unset -f cp
  [ "$(cat "$S/dst")" = v2 ] && [ ! -e "$S/dst.new" ] && ok "stage_lib keeps the old library and no .new after a failed copy" || bad "failed copy damaged dst"
else echo "SKIP  payload.sh stage_lib checks (not found at $PAY)"; fi

# uninstall removes the early unit and its wants link (the case branch, fully stubbed: its log goes
# under $W and every reboot path is a stub, so it can never touch the host)
ub=$(awk '/^uninstall\)$/{p=1; next} p && /^  ;;$/{exit} p' "$TPL")
case "$ub" in *'LOG=/tmp/iap2-bridge-uninstall.log'*'/sbin/reboot'*) ;; *) ub=""; bad "uninstall branch not found or changed shape";; esac
ub=$(printf '%s\n' "$ub" | sed -e "s#LOG=/tmp/iap2-bridge-uninstall.log#LOG=$W/uninstall.log#" -e 's#/sbin/reboot#reboot#g')
for mode in --no-reboot ""; do
  [ -n "$ub" ] || break
  rm -f "$W/rms" "$W/reboots" "$W/uninstall.log"
  ( set -- uninstall $mode
    rm(){ echo "rm $*" >> "$W/rms"; }
    reboot(){ echo reboot >> "$W/reboots"; return 0; }
    systemctl(){ echo "systemctl $*" >> "$W/reboots"; return 0; }
    for f in stop_bridge unbind_vbtd ap_down restart_vbtd audio_down popup_unbind notice_unbind bt_ui_unbind hudshim_down unbind_fw unbind_dlt mount rmdir sync pgrep kill; do eval "$f(){ :; }"; done
    OM=$W/uom R=$W/urun
    eval "$ub" ) > /dev/null 2>&1
  m=${mode:-reboot}
  command grep -qx 'rm -f /etc/systemd/system/om-hudshim-early.service' "$W/rms" && ok "uninstall ($m) removes om-hudshim-early.service" || bad "uninstall ($m) keeps om-hudshim-early.service"
  command grep -qx 'rm -f /etc/systemd/system/multi-user.target.wants/om-hudshim-early.service' "$W/rms" && ok "uninstall ($m) removes the om-hudshim-early.service wants link" || bad "uninstall ($m) keeps the wants link"
  [ -s "$W/uninstall.log" ] && ok "uninstall ($m) test logs under the scratch dir" || bad "uninstall ($m) log not redirected"
done
command grep -qx reboot "$W/reboots" 2>/dev/null && ok "uninstall without --no-reboot reboots (stubbed)" || bad "uninstall did not call the reboot stub"
# L4: / is put back read-only only if it was; a failed remount rw stops before any delete or DONE
need clear_run_dir
run_uninstall(){   # run_uninstall <mode> <mount rc> <root_ro rc>
  rm -f "$W/rms" "$W/reboots" "$W/mnts" "$W/uninstall.log"; um=$1; mrc=$2; rrc=$3
  ( set -- uninstall $um
    rm(){ echo "rm $*" >> "$W/rms"; }
    reboot(){ echo reboot >> "$W/reboots"; return 0; }
    systemctl(){ echo "systemctl $*" >> "$W/reboots"; return 0; }
    for f in stop_bridge stop_pidfiles unbind_vbtd ap_down restart_vbtd audio_down popup_unbind notice_unbind bt_ui_unbind hudshim_down unbind_fw unbind_dlt rmdir sync pgrep kill; do eval "$f(){ :; }"; done
    eval "mount(){ echo \"mount \$*\" >> \"$W/mnts\"; return $mrc; }"
    eval "root_ro(){ return $rrc; }"
    OM=$W/uom R=$W/urun
    eval "$ub" ) > "$W/uout" 2>&1
  echo $? > "$W/urc"
}
if [ -n "$ub" ]; then
  run_uninstall --no-reboot 1 1
  ! command grep -qE '^rm (-rf|-f /etc|-f '"$W"'/uom)' "$W/rms" 2>/dev/null && ! command grep -q 'RESULT: DONE' "$W/uout" && [ "$(cat "$W/urc")" != 0 ] && ok "uninstall: a failed remount rw stops - nothing deleted, no RESULT: DONE, non-zero exit" || bad "uninstall went on after a failed remount: rc=$(cat "$W/urc") $(cat "$W/rms" 2>/dev/null) $(cat "$W/uout")"
  command grep -q 'RESULT: FAILED' "$W/uout" && ok "uninstall: the failed remount is reported (RESULT: FAILED)" || bad "no FAILED line: $(cat "$W/uout")"
  run_uninstall --no-reboot 0 0
  command grep -qx 'mount -o remount,ro /' "$W/mnts" && ok "uninstall --no-reboot: / goes back read-only when it was read-only" || bad "ro not restored: $(cat "$W/mnts")"
  run_uninstall --no-reboot 0 1
  ! command grep -qx 'mount -o remount,ro /' "$W/mnts" && command grep -q 'RESULT: DONE' "$W/uout" && ok "uninstall --no-reboot: a / that was read-write stays read-write" || bad "remounted a rw / read-only: $(cat "$W/mnts")"
fi

# ================================================================ review fixes (M1, M2, L1-L9, EV/fuel)
unset -f sha cp mv dd sync 2>/dev/null
R_(){ echo "$*" >> "$LOG"; }
OM=$W/rom; R=$W/rrun; rm -rf "$OM" "$R"; mkdir -p "$OM/iap2" "$R"; : > "$LOG"
usb_mounts(){ [ -n "${STICK:-}" ] && echo "$STICK"; return 0; }
need extra_get

# ---------------------------------------------------------------- M1: boot_check reverts the shim
need ap_pid boot_check
fw_bound(){ return 0; }; vbtd_patched(){ return 0; }; sleep(){ return 0; }
audio_down(){ echo down >> "$W/adown"; }; restart_ap(){ echo restart >> "$W/arest"; }
CPAACLOG=$W/cpaac.log; : > "$CPAACLOG"
BMARK=$W/bcmark; BK=""; BC=0
bc_reset(){ rm -f "$W/adown" "$W/arest" "$R/vbtd.crashloop" "$R/crashwatch.p1" "$R/crashwatch.pid" "$BMARK" "$W/spc"; : > "$LOG"; CW=""; BK=""; RELAUNCH=""; }
# a) AppProjection runs without the shim, the restart does not help either
bc_reset; pidof(){ [ "$1" = AppProjection ] && echo 777; return 0; }; shim_pid(){ return 1; }
boot_check && bad "boot_check passed without a live shim" || ok "boot_check: no shim in AppProjection -> not come up"
[ -s "$W/arest" ] && [ "$(cat "$W/adown" 2>/dev/null)" = down ] && ok "boot_check: AppProjection without the shim -> one restart, then audio_down (bind out, stock AppProjection)" || bad "no audio_down after the failed restart: arest=$(cat "$W/arest" 2>/dev/null) adown=$(cat "$W/adown" 2>/dev/null)"
command grep -q 'reverting' "$LOG" && ok "boot_check: the revert is logged" || bad "revert not logged: $(cat "$LOG")"
# b) no AppProjection pid at all after the wait
bc_reset; pidof(){ return 0; }
boot_check && bad "boot_check passed with no AppProjection" || ok "boot_check: no AppProjection at all -> not come up"
[ "$(cat "$W/adown" 2>/dev/null)" = down ] && [ ! -e "$W/arest" ] && ok "boot_check: no AppProjection pid after the wait -> audio_down as well" || bad "no AppProjection: adown=$(cat "$W/adown" 2>/dev/null)"
# c) the shim runs in a live AppProjection; the AppProjection half passing writes the "wait K C" mark
command sleep 1000 & live=$!
bc_reset; shim_pid(){ echo "$live"; }; BK=0; BC=1
boot_check && [ ! -e "$W/adown" ] && ok "boot_check: a live AppProjection with the shim passes, nothing reverted" || bad "good boot_check failed or reverted"
[ "$(cat "$BMARK" 2>/dev/null)" = "wait 0 1" ] && ok "boot_check: once the AppProjection half passes it writes 'wait K C' (a cut during the vbtd watch is not counted)" || bad "wait mark: '$(cat "$BMARK" 2>/dev/null)'"
bc_reset; BK=0; shim_pid(){ return 1; }; pidof(){ return 0; }; boot_check
[ ! -e "$BMARK" ] && ok "boot_check: no 'wait' mark when the AppProjection half fails (the 'check' mark stays: counted)" || bad "wait mark written on failure"
# d) the shim's AppProjection gone after 5 s: shim_pid is asked again before failing
# shim_pid answers the dead pid first, then $RELAUNCH (a relaunched AppProjection that loaded the shim)
command sh -c 'exit 0' & gone=$!; wait "$gone"
shim_pid(){ n=$(cat "$W/spc" 2>/dev/null); echo $(( ${n:-0} + 1 )) > "$W/spc"; if [ -z "$n" ]; then echo "$gone"; else [ -n "$RELAUNCH" ] && echo "$RELAUNCH"; fi; }
bc_reset; boot_check && bad "boot_check passed after the shim's AppProjection went away" || ok "boot_check: the shim's AppProjection gone 5 s later (none relaunched) -> not come up"
[ "$(cat "$W/adown" 2>/dev/null)" = down ] && ok "boot_check: ... and the bind is removed (audio_down)" || bad "no audio_down after the pid went away"
bc_reset; RELAUNCH=$live; boot_check && [ ! -e "$W/adown" ] && command grep -q "AppProjection pid $gone went away, pid $live runs with the shim" "$LOG" && ok "boot_check: a relaunched AppProjection that loaded the shim passes the 5 s check (shim_pid asked again)" || bad "relaunch not accepted: $(cat "$LOG")"
# e) AppProjection pid churning without the shim: revert early, no extra restart
bc_reset; shim_pid(){ return 1; }; pidof(){ [ "$1" = AppProjection ] || return 0; n=$(cat "$W/apc" 2>/dev/null); n=$(( ${n:-900} + 1 )); echo "$n" > "$W/apc"; echo "$n"; }; rm -f "$W/apc"
boot_check && bad "boot_check passed with AppProjection churning"
[ "$(cat "$W/adown" 2>/dev/null)" = down ] && [ ! -e "$W/arest" ] && command grep -q 'AppProjection restarted 4 times in [0-9]* s without the shim staying up - reverting early' "$LOG" && [ "$(cat "$W/apc")" -lt 910 ] && ok "boot_check: AppProjection relaunched over and over -> reverted early (no 60 s wait, no extra restart)" || bad "churn: apc=$(cat "$W/apc") $(cat "$LOG")"
# f) the vbtd watch: boot_check waits for its 30 s verdict file while the watcher runs
pidof(){ return 0; }; shim_pid(){ echo "$live"; }
bc_reset; command sleep 1000 & cwp=$!; echo "$cwp" > "$R/crashwatch.pid"; CW=$cwp
( command sleep 0.5; : > "$R/vbtd.crashloop"; echo loop > "$R/crashwatch.p1" ) &
sleep(){ command sleep 0.1; }   # real (short) ticks: the verdict arrives after 0.5 s (8 s allowed)
boot_check && bad "boot_check passed although the crash-loop watcher flagged vbtd" || ok "boot_check waits for the watcher's 30 s verdict and fails on its crash-loop flag"
sleep(){ return 0; }
bc_reset; echo "$cwp" > "$R/crashwatch.pid"; CW=$cwp; echo ok > "$R/crashwatch.p1"
boot_check && ok "boot_check: the watcher's 'ok' verdict passes (the watch goes on in the background)" || bad "ok verdict failed"
kill "$cwp" 2>/dev/null; wait "$cwp" 2>/dev/null
bc_reset; echo "$cwp" > "$R/crashwatch.pid"; CW=$cwp
boot_check && ok "boot_check: a watcher that died without a verdict does not hold the check up" || bad "dead watcher blocked/failed the check"
kill "$live" 2>/dev/null; unset -f pidof shim_pid fw_bound vbtd_patched restart_ap audio_down; CW=""; BK=""

# ---------------------------------------------------------------- L1: vbtd crash-loop watch (systemd starts)
need uptime_s vbtd_start_id vbtd_dead_now vbtd_dead vbtd_revert vbtd_late_bad vbtd_crashwatch vbtd_pid
# systemd parsing: MainPID / ExecMainStartTimestampMonotonic, pidof only as the fallback
systemctl(){ [ -n "${NOANS:-}" ] && return 1; case "$*" in *MainPID*) echo "MainPID=${MP:-0}";; *ExecMainStartTimestampMonotonic*) echo "ExecMainStartTimestampMonotonic=${TS:-0}";; esac; }
pidof(){ [ -n "${NOPID:-}" ] || echo "555 556"; }
MP=4242; [ "$(vbtd_pid)" = 4242 ] && ok "vbtd_pid: systemd's MainPID of vbtd.service" || bad "vbtd_pid MainPID: $(vbtd_pid)"
MP=0; [ "$(vbtd_pid)" = 555 ] && ok "vbtd_pid: MainPID 0 -> first pidof entry" || bad "vbtd_pid fallback: $(vbtd_pid)"
TS=123456; [ "$(vbtd_start_id)" = t123456 ] && TS=0 && [ "$(vbtd_start_id)" = p555 ] && ok "vbtd_start_id: the start timestamp; the pid only when the timestamp is 0" || bad "vbtd_start_id: $(vbtd_start_id)"
# item 1: systemctl gives no answer -> nothing (the tick is skipped), never the bare pid
NOANS=1; v=$(vbtd_start_id); rc=$?; NOANS=""
[ -z "$v" ] && [ "$rc" != 0 ] && ok "vbtd_start_id: no answer from systemctl -> empty (tick skipped), not the pid" || bad "no answer: '$v' rc=$rc"
TS=0; NOPID=1; v=$(vbtd_start_id); rc=$?; NOPID=""
[ -z "$v" ] && [ "$rc" = 0 ] && ok "vbtd_start_id: timestamp 0 and no vbtd pid -> empty" || bad "ts 0 no pid: '$v' rc=$rc"
[ "$(uptime_s)" -ge 0 ] 2>/dev/null && ok "uptime_s: whole seconds from /proc/uptime" || bad "uptime_s: $(uptime_s)"
unset -f systemctl pidof
# item 2: dead = failed / no main pid on two checks 2 s apart
vbtd_dead_now(){ n=$(cat "$W/dnc" 2>/dev/null); n=$(( ${n:-0} + 1 )); echo "$n" > "$W/dnc"; [ "$(sed -n "${n}p" "$W/dseq")" = d ]; }
sleep(){ echo "$1" >> "$W/dsl"; }
rm -f "$W/dnc" "$W/dsl"; printf 'd\na\n' > "$W/dseq"; vbtd_dead && bad "vbtd_dead: a vbtd back after 2 s counted as dead" || { [ "$(cat "$W/dsl")" = 2 ] && ok "vbtd_dead: dead once, alive 2 s later -> not dead (a restart in between)" || bad "dead/alive: sleeps $(cat "$W/dsl")"; }
rm -f "$W/dnc" "$W/dsl"; printf 'd\nd\n' > "$W/dseq"; vbtd_dead && [ "$(cat "$W/dsl")" = 2 ] && ok "vbtd_dead: dead on two checks 2 s apart -> dead" || bad "dead/dead: $(cat "$W/dsl" 2>/dev/null)"
rm -f "$W/dnc" "$W/dsl"; printf 'a\n' > "$W/dseq"; ! vbtd_dead && [ ! -e "$W/dsl" ] && ok "vbtd_dead: alive -> not dead, no wait" || bad "alive: waited"
unset -f vbtd_dead_now
VBTD_WATCH_P1=30; VBTD_WATCH_ALL=180; VBTD_WATCH_WIN=60; TRIAL_LIMIT=2
# a fake clock (half seconds in $W/clk) moved by sleep: phases go by the clock, not by loop counts
sleep(){ c=$(cat "$W/clk"); case "$1" in 0.5) c=$((c + 1)) ;; 1) c=$((c + 2)) ;; 2) c=$((c + 4)) ;; *) c=$((c + 1)) ;; esac; echo "$c" > "$W/clk"; }
uptime_s(){ echo $(( $(cat "$W/clk") / 2 + 1000 )); }
# vbtd_start_id walks through $W/vids, one entry per call (the last one repeats); "-" = no answer
vbtd_start_id(){ n=$(cat "$W/vpc" 2>/dev/null); n=$(( ${n:-0} + 1 )); echo "$n" > "$W/vpc"
  v=$(sed -n "${n}p" "$W/vids"); [ "$n" -gt "$(wc -l < "$W/vids")" ] && v=$(tail -n 1 "$W/vids"); [ "$v" = - ] && return 1; echo "$v"; }
vbtd_dead(){ [ -e "$W/vdead" ] && [ "$(cat "$W/vpc")" -ge "$(cat "$W/vdead")" ]; }   # dead from call N on
unbind_vbtd(){ echo unbind >> "$W/vact"; }; restart_vbtd(){ echo restart >> "$W/vact"; }
systemctl(){ case "$*" in is-failed*) [ -e "$W/vfailed" ] ;; *) echo "systemctl $*" >> "$W/vact" ;; esac; }
TRIAL=$W/cw/boot.trial; BMARK=$W/cw/boot.mark
cw_run(){ rm -rf "$W/cw"; mkdir -p "$W/cw"; rm -f "$W/vpc" "$W/vact" "$R/vbtd.crashloop" "$R/crashwatch.p1"; : > "$LOG"; echo 0 > "$W/clk"
  echo 1 > "$TRIAL"; echo "wait 0 0" > "$BMARK"; echo $$ > "$R/crashwatch.pid"; echo 1 > "$R/bootrun.pid"; printf '%s\n' "$@" > "$W/vids"; vbtd_crashwatch; }
p1(){ cat "$R/crashwatch.p1" 2>/dev/null; }
el(){ echo $(( $(cat "$W/clk") / 2 )); }
cw_run 100 101 102 103 104 105
[ -e "$R/vbtd.crashloop" ] && [ "$(p1)" = loop ] && [ "$(tr '\n' ' ' < "$W/vact")" = "unbind systemctl reset-failed vbtd restart " ] && ok "vbtd watch: more than 3 starts in 30 s -> stock /tmp/vbtd link back, failed state reset, vbtd restarted, verdict 'loop'" || bad "crash loop: p1=$(p1) act=$(cat "$W/vact" 2>/dev/null)"
command grep -q 'vbtd crash loop: 4 restarts' "$LOG" && command grep -q 'boot counted as failed' "$LOG" && ok "vbtd watch: logged, boot counted as failed" || bad "crash loop log: $(cat "$LOG")"
cw_run - t1 t2 t3 t4 t5
[ -e "$R/vbtd.crashloop" ] && ok "vbtd watch: an instant crash at start is caught from systemd's start timestamps (no pid ever needed)" || bad "timestamp crash loop missed"
echo 30 > "$W/vdead"; cw_run t1 t1 t2 t2 t3; rm -f "$W/vdead"
[ -e "$R/vbtd.crashloop" ] && [ "$(p1)" = loop ] && [ "$(el)" = 30 ] && command grep -q 'no vbtd running after 30 s' "$LOG" && ok "vbtd watch: the unit failed fast (start limit, only 2 restarts seen) -> reverted at 30 s by the clock" || bad "failed unit: p1=$(p1) el=$(el) $(cat "$LOG")"
cw_run - - 200 200 201 201 202 202 203
[ ! -e "$R/vbtd.crashloop" ] && [ "$(p1)" = ok ] && [ ! -e "$W/vact" ] && [ "$(el)" = 180 ] && ok "vbtd watch: first start + 3 restarts tolerated, verdict 'ok', the watch runs on to 3 min by the clock" || bad "tolerated: p1=$(p1) el=$(el) act=$(cat "$W/vact" 2>/dev/null)"
late=$(( $(cat "$W/vpc") - 61 ))
[ "$late" -ge 140 ] && [ "$late" -le 160 ] && ok "vbtd watch: after the verdict about one systemctl poll a second ($late polls in 150 s)" || bad "late polls: $late"
# item 1: once a systemd start id was seen, pid ids (systemd briefly without an answer) are ignored
cw_run t1 p55 t1 p56 t1 p57 t1 p58 t1 p59 t1
[ ! -e "$R/vbtd.crashloop" ] && [ "$(p1)" = ok ] && ok "vbtd watch: pid ids between systemd start ids are not counted as restarts" || bad "t/p mix: p1=$(p1) $(cat "$LOG")"
cw_run t1 - t1 - t1 - t1 - t1 - t1
[ ! -e "$R/vbtd.crashloop" ] && [ "$(p1)" = ok ] && ok "vbtd watch: ticks with no systemctl answer are skipped (no change counted)" || bad "no-answer ticks: p1=$(p1) $(cat "$LOG")"
# item 2: at 30 s, "dead" only counts if vbtd was ever seen started or the unit failed
echo 1 > "$W/vdead"; cw_run -; rm -f "$W/vdead"
[ ! -e "$R/vbtd.crashloop" ] && [ "$(p1)" = ok ] && ok "vbtd watch: no vbtd start ever seen and the unit not failed -> not called dead at 30 s" || bad "never started: p1=$(p1) $(cat "$LOG")"
echo 1 > "$W/vdead"; : > "$W/vfailed"; cw_run -; rm -f "$W/vdead" "$W/vfailed"
[ -e "$R/vbtd.crashloop" ] && [ "$(p1)" = loop ] && ok "vbtd watch: the unit failed (no start seen) -> dead at 30 s, reverted" || bad "failed, never seen: p1=$(p1) $(cat "$LOG")"
# a crash loop after the verdict (on the phone's data): reverted, boot marked bad, boot.trial at the limit
set -- $(i=0; while [ $i -lt 100 ]; do echo t1; i=$((i+1)); done) t2 t3 t4 t5 t6
cw_run "$@"
[ -e "$R/vbtd.crashloop" ] && [ "$(p1)" = ok ] && [ "$(cat "$TRIAL")" = 2 ] && [ "$(cat "$BMARK")" = bad ] && command grep -q 'crash-looped after the come-up check - boot marked bad, boot.trial 2' "$LOG" && ok "vbtd watch: a late crash loop (after the verdict) reverts vbtd, marks the boot bad, boot.trial 2 (next boot stock)" || bad "late loop: p1=$(p1) trial=$(cat "$TRIAL") mark=$(cat "$BMARK") $(cat "$LOG")"
# item 3: boot_trial_good (bootrun's verdict / boot_cache_save) never resets over the late bad
boot_trial_good; [ "$(cat "$TRIAL")/$(cat "$BMARK")" = 2/bad ] && command grep -q 'crash loop flagged this boot - boot.trial not reset' "$LOG" && ok "boot_trial_good: skipped while \$R/vbtd.crashloop exists (late bad not overwritten)" || bad "good over crashloop: $(cat "$TRIAL")/$(cat "$BMARK")"
( BOOTC=$W/cw/bc; BOOTAP=$W/cw/ba; CONF=$W/cw/conf; echo x=1 > "$CONF"; echo "$W/cw/none" > "$R/ap_conf"; boot_cache_save ) > /dev/null 2>&1
[ "$(cat "$TRIAL")/$(cat "$BMARK")" = 2/bad ] && ok "boot_cache_save: no boot.trial reset while \$R/vbtd.crashloop exists" || bad "boot_cache_save over crashloop: $(cat "$TRIAL")/$(cat "$BMARK")"
rm -f "$R/ap_conf"
echo 150 > "$W/vdead"; cw_run t1; rm -f "$W/vdead"
[ -e "$R/vbtd.crashloop" ] && [ "$(cat "$BMARK")" = bad ] && ok "vbtd watch: vbtd failed later in the 3 min -> reverted, boot marked bad" || bad "late dead: mark=$(cat "$BMARK") $(cat "$LOG")"
cw_run t1 t2 t3 t4 t5 t6 t7 t8; echo 999999 > "$R/crashwatch.pid"
rm -f "$W/vpc" "$W/vact" "$R/vbtd.crashloop" "$R/crashwatch.p1"; vbtd_crashwatch
[ ! -e "$W/vact" ] && [ ! -e "$R/crashwatch.p1" ] && [ ! -e "$W/vpc" ] && ok "vbtd watch: stops at once when its pid file no longer names it (on/off/uninstall)" || bad "watch ignored its pid file: vpc=$(cat "$W/vpc" 2>/dev/null)"
echo $$ > "$R/crashwatch.pid"; rm -f "$R/bootrun.pid" "$W/vpc" "$W/vact"; vbtd_crashwatch
[ ! -e "$W/vact" ] && [ ! -e "$R/crashwatch.p1" ] && ok "vbtd watch: stops before the verdict when bootrun is gone (stopped by on/off)" || bad "watch outlived bootrun"
unset -f vbtd_start_id vbtd_dead unbind_vbtd restart_vbtd systemctl uptime_s
sleep(){ return 0; }
cwb=$(awk '/^crashwatch\)/{p=1; next} p && /^  ;;$/{exit} p' "$TPL")
echo "$cwb" | command grep -q 'echo \$\$ > "\$R/crashwatch.pid"' && ok "crashwatch mode writes its own pid file" || bad "crashwatch mode pid file"
for m in on off uninstall; do
  awk -v m="$m" '$0 == m ")" {p=1; next} p && /^  ;;$/{exit} p' "$TPL" | command grep -q 'stop_pidfiles bootrun apkeeper crashwatch' && ok "$m stops the vbtd watch" || bad "$m does not stop crashwatch"
done

# ---------------------------------------------------------------- M2: boot.trial state machine
need boot_trial_gate
TRIAL=$W/t/boot.trial; BMARK=$W/t/boot.mark; BSTOCK=$W/t/boot.stock; TRIAL_LIMIT=2; STOCK_RETRY_FIRST=3; STOCK_RETRY_CAP=48; CUT_LIMIT=3
tr_reset(){ rm -rf "$W/t"; mkdir -p "$W/t"; : > "$LOG"; }
gate(){ : > "$LOG"; boot_trial_gate; }
st(){ echo "$(cat "$TRIAL" 2>/dev/null)/$(cat "$BMARK" 2>/dev/null)/$(cat "$BSTOCK" 2>/dev/null)"; }
[ "$(int_or 08 x)/$(int_or 007 x)/$(int_or 0 x)/$(int_or 00 x)/$(int_or 1x y)" = "8/7/0/0/y" ] && ok "int_or drops leading zeros (08 is 8, not octal) and rejects non-digits" || bad "int_or: $(int_or 08 x) $(int_or 007 x) $(int_or 00 x)"
tr_reset
gate && [ "$(st)" = "1/armed 0 0/" ] && ok "trial: a fresh install arms (boot.mark 'armed 0 0', boot.trial 1 provisional)" || bad "fresh: $(st)"
# cut short before boot_check: not counted, but the 3rd in a row is
gate && [ "$(st)" = "1/armed 0 1/" ] && command grep -q 'cut short before its come-up check - not counted (boot.trial back to 0; 1 in a row' "$LOG" && ok "trial: a boot cut short before boot_check is not counted (boot.trial back to 0, 1 in a row, logged)" || bad "cut short: $(st) $(cat "$LOG")"
gate && [ "$(st)" = "1/armed 0 2/" ] && ok "trial: a 2nd cut-short boot in a row is not counted either" || bad "2nd cut: $(st)"
gate && [ "$(st)" = "2/armed 1 0/" ] && command grep -q 'the 3rd such boot in a row, counted as one failure' "$LOG" && ok "trial: the 3rd cut-short boot in a row counts as one failure (cut count back to 0)" || bad "3rd cut: $(st) $(cat "$LOG")"
# cut during the vbtd watch ("wait K C"): not counted
durable_set "$BMARK" "wait 1 0"
gate && [ "$(st)" = "2/armed 1 1/" ] && command grep -q 'cut short during the vbtd watch - not counted' "$LOG" && ok "trial: a boot cut during the vbtd watch (AppProjection half passed) is not counted" || bad "wait cut: $(st) $(cat "$LOG")"
# a verdict resets the cut count: bad -> counted, limit reached, stock
boot_trial_bad
gate; [ "$(st)" = "2//1 0" ] && command grep -q 'stock boot 1 of 3 before one automatic retry' "$LOG" && ok "trial: a boot that reached boot_check and failed is counted -> limit, this boot stock (stock boot 1, logged)" || bad "after bad: $(st) $(cat "$LOG")"
gate; gate; [ "$(st)" = "2//3 0" ] && ok "trial: stock boots 2 and 3 count up (boot.stock '3 0')" || bad "stock count: $(st)"
gate && [ "$(st)" = "2/armed 1 0/0 1" ] && command grep -q 'automatic retry #1 after 3 stock boots' "$LOG" && ok "trial: the 4th boot re-arms once automatically (logged; boot.trial 1 -> 2 provisional, boot.stock '0 1')" || bad "retry: $(st) $(cat "$LOG")"
boot_trial_bad
for i in 1 2 3 4 5 6; do gate && bad "retry #2 came too early (stock boot $i)"; done
[ "$(st)" = "2//6 1" ] && gate && [ "$(st)" = "2/armed 1 0/0 2" ] && ok "trial: after a failed retry the wait doubles (6 stock boots, then retry #2)" || bad "backoff: $(st)"
boot_trial_bad; echo "0 9" > "$BSTOCK"; cnt=0; while ! gate; do cnt=$((cnt+1)); [ $cnt -gt 60 ] && break; done
[ "$cnt" = 48 ] && ok "trial: the wait is capped at 48 stock boots (a broken setup is stock on 48 of 49 boots, never stock for good)" || bad "cap: $cnt stock boots"
# reached the AppProjection check and never finished it -> counted
tr_reset; echo 1 > "$TRIAL"; echo check > "$BMARK"
gate && [ "$(st)" = "2/armed 1 0/" ] && command grep -q 'never finished it - counted' "$LOG" && ok "trial: a boot cut during the AppProjection check counts (boot.trial stays 1, armed again)" || bad "check unfinished: $(st) $(cat "$LOG")"
# a retry boot cut short is not a failure either: the next boot tries again without using a retry
tr_reset; echo 2 > "$TRIAL"; echo "3 0" > "$BSTOCK"; gate; [ "$(st)" = "2/armed 1 0/0 1" ] || bad "setup retry: $(st)"
gate && [ "$(st)" = "2/armed 1 1/0 1" ] && ok "trial: a cut-short retry boot is not counted and does not use up a retry" || bad "cut retry: $(st)"
# good boot: all reset
boot_trial_good; [ "$(st)" = "0/good/" ] && ok "trial: a good boot resets boot.trial 0, mark good, stock/retry count cleared" || bad "good: $(st)"
gate && [ "$(st)" = "1/armed 0 0/" ] && ok "trial: the boot after a good one arms" || bad "after good: $(st)"
# the menu re-arms (writes boot.trial=0) while the mark still says armed: no 'restore', boot.stock cleared
tr_reset; echo "armed 1 2" > "$BMARK"; echo "5 2" > "$BSTOCK"; echo 0 > "$TRIAL"
gate && [ "$(st)" = "1/armed 0 0/" ] && ! command grep -q 'cut short' "$LOG" && ok "trial: a counter reset from the menu is respected (no restore over it, cut count and boot.stock cleared)" || bad "menu reset: $(st) $(cat "$LOG")"
tr_reset; echo junk > "$TRIAL"; gate && [ "$(st)" = "1/armed 0 0/" ] && command grep -q "unreadable ('junk')" "$LOG" && ok "trial: an unreadable boot.trial is logged and taken as 0" || bad "junk trial: $(st)"
# durable writes: dd conv=fsync + rename for the increment and the reset, no .new left
tr_reset; dd(){ echo "dd $*" >> "$W/dds"; command dd "$@"; }; rm -f "$W/dds"
gate; boot_trial_good; unset -f dd
command grep -q "of=$TRIAL.new conv=fsync" "$W/dds" && [ "$(command grep -c "of=$TRIAL.new conv=fsync" "$W/dds")" -ge 2 ] && ok "trial: boot.trial is written with dd conv=fsync for both the increment and the reset" || bad "dd: $(cat "$W/dds")"
command grep -q "of=$BMARK.new conv=fsync" "$W/dds" && ok "trial: boot.mark is written durably too" || bad "boot.mark not via dd"
ls "$W/t" | command grep -q '\.new$' && bad "a .new file was left behind" || ok "trial: no .new file left behind"
# boot.trial / boot.mark cannot be written (also as root: dd and the rename fail) -> stock boot
tr_reset; dd(){ return 1; }; mv(){ return 1; }
gate && bad "trial: armed although boot.trial cannot be written" || { command grep -q 'cannot write boot.trial' "$LOG" && ok "trial: an unwritable boot.trial / boot.mark means a stock boot (logged)" || bad "unwritable: $(cat "$LOG")"; }
unset -f dd mv
# durable_set: the generic helper
durable_set "$W/t/x" hello && [ "$(cat "$W/t/x")" = hello ] && [ ! -e "$W/t/x.new" ] && ok "durable_set writes the value by rename" || bad "durable_set"
mv(){ return 1; }; durable_set "$W/t/x" bye && bad "durable_set reported success after a failed rename" || ok "durable_set fails when the rename fails"; unset -f mv
[ "$(cat "$W/t/x")" = hello ] && [ ! -e "$W/t/x.new" ] && ok "durable_set keeps the old value and no .new after a failed rename" || bad "durable_set failure state"

# boot branch: history rotation only for a boot that arms (L7), stock boots append to the boot log
bo=$(awk '/^boot\)/{p=1; next} p && /^  ;;$/{exit} p' "$TPL")
if [ -n "$bo" ]; then
  boot_case(){   # boot_case <expect>
    ( rotate_boot_history(){ echo rotated >> "$W/rot"; }
      make_fifo(){ :; }; audio_off_reason(){ echo off; }; ui_off(){ return 0; }; ui_off_reason(){ echo x; }
      notice_wanted(){ return 1; }; patch_vbtd(){ return 0; }; setsid(){ :; }; sync(){ :; }
      VBTD_PATCHED_SHA=psha; CPAAC_SHA=csha; BOOTLOG=$W/bootlog; R=$W/brun; mkdir -p "$R"
      eval "$bo" ) > /dev/null 2>&1
  }
  OMB=$OM; OM=$W/bom; rm -rf "$OM"; mkdir -p "$OM/iap2"; TRIAL=$OM/iap2/boot.trial; BMARK=$OM/iap2/boot.mark; BSTOCK=$OM/iap2/boot.stock
  echo "previous run" > "$W/bootlog"; rm -f "$W/rot"
  boot_case; boot_case
  [ ! -e "$W/rot" ] && command grep -q 'previous run' "$W/bootlog" && [ "$(command grep -c 'start at boot is off' "$W/bootlog")" = 1 ] && ok "boot: start at boot off -> no rotation, the last boot log kept, the 'off' line once" || bad "boot off: rot=$(cat "$W/rot" 2>/dev/null) log=$(cat "$W/bootlog")"
  : > "$OM/iap2/autostart"; echo 2 > "$TRIAL"; echo "failed attempt" > "$W/bootlog"; rm -f "$W/rot"
  boot_case
  [ ! -e "$W/rot" ] && command grep -q 'failed attempt' "$W/bootlog" && command grep -q 'left stock this boot' "$W/bootlog" && command grep -q 'stock boot 1 of 3' "$W/bootlog" && ok "boot: a stock boot (limit) does not rotate history and appends to the failed attempt's log" || bad "stock boot: rot=$(cat "$W/rot" 2>/dev/null) log=$(cat "$W/bootlog")"
  echo 0 > "$TRIAL"; rm -f "$W/rot"
  boot_case
  [ "$(cat "$W/rot" 2>/dev/null)" = rotated ] && ! command grep -q 'failed attempt' "$W/bootlog" && command grep -q 'early part done' "$W/bootlog" && [ "$(cat "$TRIAL")" = 1 ] && [ "$(cat "$BMARK")" = "armed 0 0" ] && ok "boot: an armed boot rotates history, starts a fresh boot log, writes boot.mark + boot.trial" || bad "armed boot: rot=$(cat "$W/rot" 2>/dev/null) trial=$(cat "$TRIAL") log=$(cat "$W/bootlog")"
  [ ! -e /tmp/iap2-boot-gate.log ] && ok "boot: the gate's scratch log is removed" || bad "gate scratch log left"
  OM=$OMB
else bad "boot branch not found"; fi
# bootrun's main path, stubbed: the watch starts first, the worker / AP / DHCP come up before
# boot_check waits for the watch, the "check" mark is down before boot_check, and CW reaches it
bb=$(awk '/^bootrun\)/{p=1; next} p && /^  ;;$/{exit} p' "$TPL")
if [ -n "$bb" ]; then
  brb=$(printf '%s\n' "$bb" | sed -e "s#/tmp/vbtd#$W/tvbtd#g" -e "s#/tmp/session_appmgr.env#$W/senv#g")
  br_run(){   # br_run <boot_check rc>
    rm -rf "$W/br"; mkdir -p "$W/br/om/iap2" "$W/br/run" "$W/br/b"; : > "$W/order"
    ( OM=$W/br/om; R=$W/br/run; B=$W/br/b; LOG=$W/br/log; BOOTLOG=$W/br/log; BLOG=$W/br/blog; APLOG=$W/br/aplog
      CONF=$B/iap2bt.conf; BOOTC=$OM/iap2/boot.conf; BOOTAP=$OM/iap2/boot-ap.conf
      TRIAL=$OM/iap2/boot.trial; BMARK=$OM/iap2/boot.mark; BSTOCK=$OM/iap2/boot.stock; _vbt_name=""
      printf 'ssid=T-CarPlay\npassphrase=not-a-real-key\nchannel=149\nev=1\n' > "$BOOTC"
      echo 2 > "$TRIAL"; echo "armed 1 2" > "$BMARK"; echo 1 > "$R/bootrun.pid"
      AP_SSID=T-CarPlay; AP_PSK=not-a-real-key
      o(){ echo "$*" >> "$W/order"; }
      setsid(){ o "watch $*"; }
      vbtd_pid(){ echo 4242; }; vbtd_patched(){ return 0; }; cmp(){ return 0; }; cp(){ :; }
      ev_fuel_lines(){ echo ev=0; }; ev_fuel_note(){ :; }; append_extra_boot(){ :; }
      start_iap2bt(){ o worker; }; evict_oem_wifi(){ :; }; load_wifi(){ :; }
      ap_up_saved(){ o ap; }; ap_finish(){ o ap_finish; }; ap_up(){ o ap_full; }; write_ids(){ :; }; ensure_ll6(){ :; }
      dhcp_up(){ o dhcp; }; ap_chan(){ echo 149; }; stop_bridge(){ o stop_bridge; }
      boot_check(){ o "boot_check CW=${CW:-} BK=$BK BC=$BC mark=$(cat "$BMARK")"; return $BCRC; }
      hudshim_trial_reset(){ :; }; hudshim_up(){ :; }; lane_send(){ :; }; ap_on_air(){ return 1; }
      start_flight_watch(){ :; }; diag_wanted(){ return 1; }; sync(){ :; }; stop_pidfiles(){ o "stop $*"; }
      BCRC=$1; eval "$brb" ) > /dev/null 2>&1
  }
  : > "$W/tvbtd"; echo x > "$W/senv"
  br_run 0
  ord=$(tr '\n' '|' < "$W/order")
  case "$ord" in "stop crashwatch|watch sh "*" crashwatch|worker|ap|ap_finish|dhcp|boot_check CW="?*" BK=1 BC=2 mark=check|"*) ok "bootrun: the vbtd watch starts first, worker + AP + DHCP come up before boot_check, which gets CW and sees the 'check' mark" ;;
    *) bad "bootrun order: $ord" ;; esac
  [ "$(cat "$W/br/om/iap2/boot.trial")/$(cat "$W/br/om/iap2/boot.mark")" = "0/good" ] && ok "bootrun: a passing boot_check -> boot.trial 0, mark good (durable helpers)" || bad "bootrun good: $(cat "$W/br/om/iap2/boot.trial")/$(cat "$W/br/om/iap2/boot.mark")"
  command grep -qx 'ev=0' "$W/br/b/iap2bt.conf" && ! command grep -qx 'ev=1' "$W/br/b/iap2bt.conf" && ok "bootrun refreshes ev=/fuel= over an older saved config" || bad "bootrun ev refresh: $(cat "$W/br/b/iap2bt.conf")"
  br_run 1
  [ "$(cat "$W/br/om/iap2/boot.trial")/$(cat "$W/br/om/iap2/boot.mark")" = "2/bad" ] && ok "bootrun: a failing boot_check -> mark bad, boot.trial kept" || bad "bootrun bad: $(cat "$W/br/om/iap2/boot.trial")/$(cat "$W/br/om/iap2/boot.mark")"
  rm -f "$W/tvbtd"; ln -s /app/bin/vbtd-51 "$W/tvbtd"; br_run 0
  ! command grep -q '^watch' "$W/order" && command grep -q '^boot_check CW= ' "$W/order" && ok "bootrun: no watch when /tmp/vbtd is still the stock link" || bad "watch started on a stock link: $(cat "$W/order")"
  rm -f "$W/tvbtd"; : > "$W/tvbtd"
  # a crash loop already flagged (the watcher reverted vbtd during the wait): no re-patch
  br_late(){ ( R=$W/br/run; LOG=$W/br/log; vbtd_patched(){ return 1; }; patch_vbtd(){ o patch; }; restart_vbtd(){ o restart; }; o(){ echo "$*" >> "$W/order"; }
      : > "$W/order"; : > "$R/vbtd.crashloop"
      eval "$(printf '%s\n' "$bb" | awk '/^  if vbtd_patched; then L "vbtd runs the patched/{p=1} p{print} p && /^  fi$/{exit}')" ) > /dev/null 2>&1; }
  br_late; [ ! -s "$W/order" ] && command grep -q 'not patched again this boot' "$W/br/log" && ok "bootrun: vbtd reverted after a crash loop is not patched again this boot" || bad "re-patched after a crash loop: $(cat "$W/order")"
else bad "bootrun branch not found"; fi

# ---------------------------------------------------------------- L2: pid-file kills check the cmdline
need pidfile_pat stop_pidfiles
R=$W/krun; rm -rf "$R"; mkdir -p "$R" "$W/kb3"
printf '#!/bin/sh\nwhile :; do sleep 1; done\n' > "$W/kb3/iap2_bridge.sh"; chmod +x "$W/kb3/iap2_bridge.sh"
cp "$W/kb3/iap2_bridge.sh" "$W/kb3/iap2bt"
sh "$W/kb3/iap2_bridge.sh" apkeeper & k1=$!
"$W/kb3/iap2bt" dhcpd "$W/conf" & k2=$!
command sleep 1000 & k3=$!
sh "$W/kb3/iap2_bridge.sh" chanmon & k4=$!
command sleep 1
echo "$k1" > "$R/apkeeper.pid"; echo "$k2" > "$R/dhcpd.pid"; echo "$k3" > "$R/dltkeeper.pid"; echo "$k4" > "$R/sniff.pid"; echo "$$ junk" > "$R/bootrun.pid"
stop_pidfiles apkeeper dhcpd dltkeeper sniff bootrun; command sleep 1
! alive "$k1" && ! alive "$k2" && ok "stop_pidfiles stops the programs their pid files name (apkeeper, iap2bt dhcpd)" || bad "stop_pidfiles missed: k1=$(alive "$k1" && echo alive) k2=$(alive "$k2" && echo alive)"
alive "$k3" && ok "stop_pidfiles leaves a reused pid that is not the keeper (cmdline checked)" || bad "stop_pidfiles killed an unrelated process from a stale pid file"
alive "$k4" && ok "stop_pidfiles does not kill another helper of ours named in the wrong pid file" || bad "sniff.pid killed the chanmon helper"
( kill(){ echo "kill $*" >> "$W/kills"; }; pidfile_pat(){ echo "*"; }; rm -f "$W/kills"; echo "$$ junk 12x" > "$R/bootrun.pid"; stop_pidfiles bootrun )
[ ! -e "$W/kills" ] && ok "stop_pidfiles never kills its own pid and skips junk in a pid file (even with a pattern that matches anything)" || bad "stop_pidfiles killed: $(cat "$W/kills")"
kill "$k3" "$k4" 2>/dev/null; wait 2>/dev/null
for n in apkeeper chanmon dltkeeper bootrun dhcpd sniff flightwatch wpa5; do
  [ "$(pidfile_pat "$n")" != "-no-match-" ] || bad "no cmdline pattern for $n.pid"
done; ok "every pid file the script writes has a cmdline pattern"
left=$(command grep -nE 'cat "\$R/[a-z0-9]+\.pid"[^)]*\)[^;]*; do kill' "$TPL")
[ -z "$left" ] && ok "no unchecked pid-file kill left in the template" || bad "unchecked pid-file kills: $left"

# ---------------------------------------------------------------- L3: off keeps the hudshim.off it set
R=$W/crun; rm -rf "$R"; mkdir -p "$R/notice"; : > "$R/hudshim.off"; : > "$R/pid"; : > "$R/.dot"; clear_run_dir
[ -e "$R/hudshim.off" ] && [ ! -e "$R/pid" ] && [ ! -e "$R/notice" ] && [ ! -e "$R/.dot" ] && ok "clear_run_dir keeps the hudshim.off kill switch, removes everything else" || bad "clear_run_dir: $(ls -a "$R" 2>&1)"
rm -f "$R/hudshim.off"; : > "$R/pid"; clear_run_dir; [ ! -e "$R" ] && ok "clear_run_dir removes \$R when there is no kill switch" || bad "R left"
ob=$(awk '/^off\)$/{p=1; next} p && /^  ;;$/{exit} p' "$TPL")
echo "$ob" | awk '/hudshim_down/{h=NR} /clear_run_dir/{c=NR} END{exit !(h && c && h < c)}' && ! echo "$ob" | command grep -q 'rm -rf "\$R"' && ok "off: hudshim_down runs before clear_run_dir, no rm -rf \$R" || bad "off branch order"

# ---------------------------------------------------------------- L4: on restores / to ro only if it was ro
eval "$(extract root_ro | sed "s#/proc/mounts#$W/pmounts#")"
printf 'rootfs / rootfs rw 0 0\n/dev/root / ext4 ro,relatime 0 0\n' > "$W/pmounts"; root_ro && ok "root_ro: / read-only (last / line)" || bad "root_ro missed ro"
printf '/dev/root / ext4 rw,relatime 0 0\n' > "$W/pmounts"; root_ro && bad "root_ro: rw taken as ro" || ok "root_ro: / read-write"
printf '/dev/root / ext4 rw,errors=remount-ro 0 0\n' > "$W/pmounts"; root_ro && bad "root_ro: 'errors=remount-ro' taken as ro" || ok "root_ro: an option merely containing 'ro' is not read-only"
onb=$(awk '/^  if grep -q .Owner Tools: enable native wireless Apple CarPlay. /{p=1} p{print} p && /^  fi$/{exit}' "$TPL" | sed "s#/app/data/vbt/bt_cal.conf#$W/btcal#g")
if [ -n "$onb" ]; then
  for ro in 0 1; do
    echo 'Owner Tools: enable native wireless Apple CarPlay' > "$W/btcal"; : > "$W/mnts"
    ( mount(){ echo "mount $*" >> "$W/mnts"; }; eval "root_ro(){ return $ro; }"; eval "$onb" )
    if [ "$ro" = 0 ]; then
      command grep -qx 'mount -o remount,ro /' "$W/mnts" && [ ! -e "$W/btcal" ] && ok "on: bt_cal cleanup puts a read-only / back to read-only" || bad "on ro: $(cat "$W/mnts")"
    else
      ! command grep -qx 'mount -o remount,ro /' "$W/mnts" && [ ! -e "$W/btcal" ] && ok "on: bt_cal cleanup leaves a read-write / read-write" || bad "on rw: $(cat "$W/mnts")"
    fi
  done
else bad "on: bt_cal block not found"; fi

# ---------------------------------------------------------------- L5: firewall add/delete symmetry
need fw_rules fw_up fw_down
AP_NET=10.42.0.0/24
# iptables/ip6tables stubs keep their INPUT chain in a file: -C checks, -I adds, -D deletes one
ipt(){ f=$W/fw.$1; shift; op=$1; shift; [ "$1" = INPUT ] && shift; rule="$*"; touch "$f"
  case "$op" in
    -C) command grep -qxF -- "$rule" "$f" ;;
    -I) { echo "$rule"; cat "$f"; } > "$f.n"; mv "$f.n" "$f"; echo "$rule" >> "$W/fw.inserts" ;;
    -D) command grep -qxF -- "$rule" "$f" || return 1; awk -v r="$rule" '!d && $0 == r {d=1; next} {print}' "$f" > "$f.n"; mv "$f.n" "$f" ;;
  esac; }
iptables(){ ipt 4 "$@"; }; ip6tables(){ ipt 6 "$@"; }
rm -f "$W"/fw.*; printf '%s\n' "-i wlan0 -j ACCEPT" "-i eth0 -j ACCEPT" > "$W/fw.4"; printf '%s\n' "-i wlan0 -j ACCEPT" > "$W/fw.6"
fw_up
! command grep -qx -- '-i wlan0 -j ACCEPT' "$W/fw.4" "$W/fw.6" && ok "fw_up removes the blanket 'INPUT -i wlan0 -j ACCEPT' of older builds (v4 + v6)" || bad "blanket rule left: $(cat "$W/fw.4" "$W/fw.6")"
command grep -qx -- "-i wlan0 -s 10.42.0.0/24 -j ACCEPT" "$W/fw.4" && command grep -qx -- "-i wlan0 -p udp --dport 67:68 -j ACCEPT" "$W/fw.4" && command grep -qx -- "-i wlan0 -p udp --dport 5353 -j ACCEPT" "$W/fw.4" && ok "fw_up (IPv4): AP subnet 10.42.0.0/24, DHCP udp 67-68, mDNS udp 5353 on wlan0" || bad "v4 rules: $(cat "$W/fw.4")"
command grep -qx -- "-i wlan0 -s fe80::/10 -j ACCEPT" "$W/fw.6" && command grep -qx -- "-i wlan0 -p udp --dport 5353 -j ACCEPT" "$W/fw.6" && ok "fw_up (IPv6): link-local fe80::/10 and mDNS on wlan0" || bad "v6 rules: $(cat "$W/fw.6")"
! command grep -E -- '-i wlan0' "$W/fw.4" "$W/fw.6" | command grep -vqE -- '-s |--dport ' && ok "fw_up: every wlan0 ACCEPT is limited by source or port" || bad "an unrestricted wlan0 rule: $(cat "$W/fw.4" "$W/fw.6")"
n1=$(cat "$W/fw.4" "$W/fw.6" | wc -l); fw_up; n2=$(cat "$W/fw.4" "$W/fw.6" | wc -l)
[ "$n1" = "$n2" ] && [ "$(wc -l < "$W/fw.inserts")" = 5 ] && ok "fw_up twice adds nothing twice (-C before -I)" || bad "duplicates: $n1 -> $n2, inserts $(wc -l < "$W/fw.inserts")"
fw_down
[ "$(cat "$W/fw.4")" = "-i eth0 -j ACCEPT" ] && [ ! -s "$W/fw.6" ] && ok "fw_down removes exactly what fw_up added (other rules stay)" || bad "after fw_down: $(cat "$W/fw.4") / $(cat "$W/fw.6")"
echo "-i wlan0 -j ACCEPT" >> "$W/fw.4"; fw_down; [ "$(cat "$W/fw.4")" = "-i eth0 -j ACCEPT" ] && ok "fw_down also removes an older build's blanket rule" || bad "legacy rule kept by fw_down"
unset -f iptables ip6tables ipt
command grep -q 'INPUT -i wlan0 -j ACCEPT 2>>' "$TPL" && bad "the template still inserts the blanket wlan0 rule" || ok "no blanket wlan0 insert left in the template"

# ---------------------------------------------------------------- L6: country from extra.conf
cblock=$(awk '/^AP_COUNTRY=DK; AP_COUNTRY_BAD=""$/{p=1} p{print} p && /^esac$/{exit}' "$TPL")
cc_try(){ printf '%s\n' "$1" > "$OM/iap2/extra.conf"; eval "$cblock"; echo "$AP_COUNTRY/${AP_COUNTRY_BAD}"; }
[ -n "$cblock" ] || bad "country block not found"
[ "$(cc_try 'hud_tty=/dev/ttyS1')" = "DK/" ] && ok "country: default stays DK" || bad "default country $(cc_try 'hud_tty=/dev/ttyS1')"
[ "$(cc_try 'country=AU')" = "AU/" ] && ok "country: extra.conf country=AU is used" || bad "country=AU -> $(cc_try 'country=AU')"
[ "$(cc_try 'country=au')" = "DK/au" ] && ok "country: lowercase is refused (DK kept, value noted for the log)" || bad "country=au -> $(cc_try 'country=au')"
[ "$(cc_try 'country=AUS')" = "DK/AUS" ] && [ "$(cc_try 'country=A1')" = "DK/A1" ] && [ "$(cc_try 'country=A;')" = "DK/A;" ] && ok "country: not exactly two capital letters -> DK" || bad "bad country values accepted"
printf 'country=AU\r\ncountry=US  \n' > "$OM/iap2/extra.conf"; eval "$cblock"; [ "$AP_COUNTRY" = US ] && ok "country: CRLF and trailing blanks tolerated, the last line wins" || bad "last-wins: $AP_COUNTRY"
STICK=$W/stick; mkdir -p "$STICK"; echo country=NZ > "$STICK/iap2_extra.conf"; eval "$cblock"; [ "$AP_COUNTRY" = NZ ] && ok "country: the stick's iap2_extra.conf overrides (appended after extra.conf)" || bad "stick country: $AP_COUNTRY"
STICK=""; rm -f "$OM/iap2/extra.conf"
need ap_txt ap_gen_creds psk_usable conf_24 conf_5 country_note
R=$W/c6; mkdir -p "$R"
WPA_CTRL=/var/run/wpa_supplicant; OWNER_AP_CONF=$W/no-owner.conf; SSID=T-CarPlay; PSK=not-a-real-key
AP_COUNTRY=AU; AP_COUNTRY_BAD=""; conf_5 5745 owner > /dev/null
command grep -qx 'country=AU' "$R/5g-wpa_ap.conf" && ok "conf_5 writes the configured country" || bad "conf_5 country: $(command grep country "$R/5g-wpa_ap.conf")"
: > "$LOG"; AP_COUNTRY_BAD=xx; country_note; command grep -q "country='xx' in extra.conf is not two capital letters - using AU" "$LOG" && ok "country_note logs a refused value" || bad "country_note: $(cat "$LOG")"
command grep -q 'for cc in \$AP_COUNTRY' "$TPL" && ! command grep -q 'with DK/GB' "$TPL" && ok "ap_up tries the configured country (no hard-coded DK left in the probe)" || bad "ap_up still hard-codes DK"

# ---------------------------------------------------------------- L8: PSK files mode 600 from creation
umask 022; R=$W/urun8; rm -rf "$R"; mkdir -p "$R"
: > "$R/wpa_ap.conf"; chmod 644 "$R/wpa_ap.conf"; conf_24 > /dev/null
[ "$(stat -c %a "$R/wpa_ap.conf")" = 600 ] && ok "conf_24: the generated AP config is mode 600 (umask 022, an older 644 copy replaced)" || bad "conf_24 mode $(stat -c %a "$R/wpa_ap.conf")"
conf_5 5745 alt > /dev/null; [ "$(stat -c %a "$R/5g-wpa_ap.conf")" = 600 ] && ok "conf_5: mode 600" || bad "conf_5 mode $(stat -c %a "$R/5g-wpa_ap.conf")"
need fw_build ev_flag fuel_value hud_profile_line ev_fuel_lines ev_fuel_note write_conf append_extra_boot
CONF=$W/c8/iap2bt.conf; mkdir -p "$W/c8"; : > "$CONF"; chmod 644 "$CONF"
VERSION_TXT=$W/version.txt; echo 5W.XXX.S5W_L.001.001.260319 > "$VERSION_TXT"; VBTD_FW_BUILD=260128
AP_SSID=T-CarPlay; AP_PSK=not-a-real-key; CH=149; PORTS=7000; SRCV=""
# a writer that checks the mode while the passphrase is going in
write_conf; [ "$(stat -c %a "$CONF")" = 600 ] && [ ! -e "$CONF.new" ] && ok "write_conf: iap2bt.conf mode 600 (was 644), no .new left" || bad "write_conf mode $(stat -c %a "$CONF")"
( umask 022; echo x | psk_write "$W/c8/p2" ); [ "$(stat -c %a "$W/c8/p2")" = 600 ] && ok "psk_write: mode 600 whatever the caller's umask" || bad "psk_write mode"
command grep -q 'umask 077; cat > "\$1.new"' "$TPL" && ok "psk_write creates the file under umask 077 (never readable, even before the chmod)" || bad "psk_write without umask 077"
EXTRA_MARK="# --- iap2 extra.conf (runtime, not cached in boot.conf) ---"
echo hud_tty=/dev/ttyS1 > "$OM/iap2/extra.conf"; append_extra_boot test; [ "$(stat -c %a "$CONF")" = 600 ] && ok "append_extra_boot keeps iap2bt.conf at 600" || bad "append_extra_boot mode $(stat -c %a "$CONF")"
rm -f "$OM/iap2/extra.conf"
BOOTC=$W/c8/boot.conf; BOOTAP=$W/c8/boot-ap.conf; TRIAL=$W/c8/boot.trial; BMARK=$W/c8/boot.mark; BSTOCK=$W/c8/boot.stock
: > "$BOOTC"; : > "$BOOTAP"; chmod 644 "$BOOTC" "$BOOTAP"; echo "$R/wpa_ap.conf" > "$R/ap_conf"; boot_cache_save
[ "$(stat -c %a "$BOOTC")/$(stat -c %a "$BOOTAP")" = 600/600 ] && command grep -q 'psk="not-a-real-key"' "$BOOTAP" && ok "boot_cache_save: boot.conf and boot-ap.conf mode 600" || bad "boot cache modes $(stat -c %a "$BOOTC")/$(stat -c %a "$BOOTAP")"
umask 077

# ---------------------------------------------------------------- L9: ap_creds reads AP supplicants only
need conf_creds ap_txt ap_gen_creds psk_usable ap_creds
AP_STA_CONF=$W/sta.conf; AP_AP_CONF=$W/ap.conf
printf 'network={\n    ssid="HomeWifi"\n    psk="station-secret"\n}\n' > "$AP_STA_CONF"
printf 'network={\n    ssid="T-CarPlay"\n    mode=2\n    psk="ap-secret-xyz"\n}\n' > "$AP_AP_CONF"
ap_ssid(){ :; }; proc_conf(){ case "$1" in 111) echo "$AP_AP_CONF";; 222) echo "$AP_STA_CONF";; esac; }
pidof(){ case "$1" in wpa_supplicant) echo "222 111";; esac; return 0; }   # the station supplicant listed first
ap_pids(){ echo 111; }; _vbt_name=""
ap_creds; [ "$AP_PSK" = ap-secret-xyz ] && [ "$AP_SSID" = T-CarPlay ] && ok "ap_creds takes the AP supplicant's network, never the station's listed first" || bad "ap_creds took '$AP_SSID' (${#AP_PSK} chars)"
ap_pids(){ :; }; ap_creds; [ "$AP_PSK" != station-secret ] && [ "$AP_SSID" != HomeWifi ] && ok "ap_creds with only a station supplicant running does not hand out its home Wi-Fi" || bad "ap_creds used the station's network"
command grep -q "passphrase ${#AP_PSK} chars" "$LOG" && ! command grep -q 'station-secret\|ap-secret-xyz' "$LOG" && ok "ap_creds logs the passphrase length only" || bad "ap_creds logged a passphrase"
unset -f ap_ssid proc_conf pidof ap_pids

# ---------------------------------------------------------------- EV / fuel in iap2bt.conf
AP_SSID=T-CarPlay; AP_PSK=not-a-real-key
evc(){ echo "$1" > "$VERSION_TXT"; rm -f "$OM/iap2/extra.conf"; [ -n "${2:-}" ] && printf '%b' "$2" > "$OM/iap2/extra.conf"; : > "$LOG"; write_conf; command grep -E '^(ev|fuel)=' "$CONF" | tr '\n' ' '; }
[ "$(evc 5W.XXX.S5W_L.001.001.260128)" = "ev=1 " ] && ok "write_conf 260128 (IONIQ): ev=1, no fuel line (worker reports Electric)" || bad "260128: $(evc 5W.XXX.S5W_L.001.001.260128)"
[ "$(evc 5W.XXX.S5W_L.001.001.260820)" = "ev=1 " ] && ok "write_conf 260820 (IONIQ): ev=1, no fuel line" || bad "260820: $(evc 5W.XXX.S5W_L.001.001.260820)"
[ "$(evc 5W.XXX.S5W_L.001.001.260319)" = "ev=0 " ] && ok "write_conf 260319 (Sportage): ev=0, no default fuel" || bad "260319: $(evc 5W.XXX.S5W_L.001.001.260319)"
[ "$(evc 5W.XXX.S5W_L.001.001.260319 'hud_tty=/dev/ttyS1\nfuel=Diesel\n')" = "ev=0 fuel=Diesel " ] && ok "write_conf 260319 + extra.conf fuel=Diesel: ev=0 fuel=Diesel" || bad "260319 diesel: $(evc 5W.XXX.S5W_L.001.001.260319 'fuel=Diesel\n')"
[ "$(evc 5W.XXX.S5W_L.001.001.260319 'ev=1\n')" = "ev=1 " ] && ok "extra.conf ev=1 overrides the 260319 default" || bad "ev=1 override"
[ "$(evc 5W.XXX.S5W_L.001.001.260128 'ev=0\nfuel=Gasoline,Electric\n')" = "ev=0 fuel=Gasoline,Electric " ] && ok "extra.conf ev=0 / fuel= override the IONIQ default" || bad "IONIQ override"
[ "$(evc 5W.XXX.S5W_L.001.001.260319 'fuel=Die;sel\n')" = "ev=0 " ] && command grep -q "fuel='Die;sel' in extra.conf ignored" "$LOG" && ok "a fuel= value with other than letters/commas is dropped and logged" || bad "bad fuel: $(cat "$LOG")"
[ "$(evc 5W.XXX.S5W_L.001.001.260319 'ev=yes\n')" = "ev=0 " ] && ok "an ev= value other than 0/1 falls back to the firmware default" || bad "ev=yes"
VBTD_FW_BUILD=260319; [ "$(evc garbage)" = "ev=0 " ] && VBTD_FW_BUILD=260128 && [ "$(evc garbage)" = "ev=1 " ] && ok "no readable /etc/version.txt: the vbtd profile decides" || bad "fallback to VBTD_FW_BUILD"
echo 5W.XXX.S5W_L.001.001.260319 > "$VERSION_TXT"; STICK=$W/stick; printf 'fuel=Diesel\r\n' > "$STICK/iap2_extra.conf"; rm -f "$OM/iap2/extra.conf"; : > "$LOG"; write_conf
command grep -qx 'fuel=Diesel' "$CONF" && ok "fuel= from the stick's iap2_extra.conf (CRLF) is used" || bad "stick fuel: $(cat "$CONF")"
command grep -q 'vehicle: firmware 260319, ev=0 fuel=Diesel' "$LOG" && ok "write_conf logs the vehicle line (firmware, ev, fuel)" || bad "vehicle log: $(cat "$LOG")"
hpc(){ echo "$1" > "$VERSION_TXT"; rm -f "$OM/iap2/extra.conf"; [ -n "${2:-}" ] && printf '%b' "$2" > "$OM/iap2/extra.conf"; : > "$LOG"; write_conf; command grep -c '^hud_profile=' "$CONF"; command grep '^hud_profile=' "$CONF" | head -1; }
rm -f "$STICK/iap2_extra.conf"
[ "$(hpc 5W.XXX.S5W_L.001.001.260319 | tr '\n' ' ')" = "1 hud_profile=3gen " ] && ok "write_conf 260319 pins hud_profile=3gen (no late switch to the Inster profile)" || bad "260319 hud_profile: $(hpc 5W.XXX.S5W_L.001.001.260319 | tr '\n' ' ')"
[ "$(hpc 5W.XXX.S5W_L.001.001.260128 | head -1)" = 0 ] && [ "$(hpc 5W.XXX.S5W_L.001.001.260820 | head -1)" = 0 ] && ok "IONIQ firmwares get no hud_profile line (upstream auto-detect unchanged)" || bad "IONIQ hud_profile line"
[ "$(hpc 5W.XXX.S5W_L.001.001.260319 'hud_profile=2d\n' | head -1)" = 0 ] && ok "extra.conf hud_profile= wins: no pinned line written for 260319" || bad "hud_profile override"
command grep -q 'vehicle: firmware 260319, ev=0 hud_profile=3gen' "$LOG" || { hpc 5W.XXX.S5W_L.001.001.260319 >/dev/null; }
command grep -q 'hud_profile=3gen' "$LOG" && ok "the vehicle log line shows the pinned profile" || bad "vehicle log hud_profile: $(cat "$LOG")"
rm -f "$STICK/iap2_extra.conf"; STICK=""
command grep -q '^passphrase=not-a-real-key$' "$CONF" && command grep -q '^ssid=T-CarPlay$' "$CONF" && ok "write_conf still writes the AP fields" || bad "write_conf lost fields"

# ---------------------------------------------------------------- EV: no 0x2FC reader when ev=0
need dlt_keeper ev_soc
DLTDIR=$W/dlt; mkdir -p "$DLTDIR" "$W/dbin"; : > "$DLTDIR/a.dlt"
DLTLIVE=$W/dltlive.log; EVSOC=$W/ev-soc; CPAACLOG=$W/cpaac.log
cat > "$W/dbin/dlt-convert" <<'DC'
#!/bin/sh
echo "5 2026/12/21 10:00:00.000000 1 ECU1 HOME CAN log V 1 [debugCANFrame CAN ID: 0x2fc Data: 00 11 22 33 44 55 66 6e"
echo "6 2026/12/21 10:00:00.100000 1 ECU1 PRJA CTRL log I 1 hello"
DC
chmod +x "$W/dbin/dlt-convert"
dk_run(){ rm -f "$EVSOC" "$R/ev.raw"; ( PATH=$W/dbin:$PATH; eval "ev_flag(){ echo $1; }"; pidof(){ :; }; sleep(){ exit 0; }; dlt_keeper ) > /dev/null 2>&1; }
dk_run 1; [ "$(cat "$EVSOC" 2>/dev/null)" = 55.0 ] && ok "dlt keeper with ev=1 keeps the battery charge from CAN 0x2FC (as before)" || bad "ev=1: ev-soc '$(cat "$EVSOC" 2>/dev/null)'"
dk_run 0; [ ! -e "$EVSOC" ] && [ ! -e "$R/ev.raw" ] && ok "dlt keeper with ev=0 reads no 0x2FC frames and writes no ev-soc" || bad "ev=0 wrote ev-soc '$(cat "$EVSOC" 2>/dev/null)'"
command grep -q 'PRJA' "$DLTLIVE" && command grep -q 'ev=0 - battery charge (CAN 0x2FC) not read' "$DLTLIVE" && ok "dlt keeper with ev=0 still collects the diagnostic log (and says why there is no charge)" || bad "ev=0 keeper log: $(cat "$DLTLIVE")"

# ---------------------------------------------------------------- AP passphrase from iap2_ap.txt (release archives ship PSK empty)
need ap_txt ap_gen_creds psk_usable conf_24 conf_5 conf_24_saved conf_24_any ap_start
BOOTAP=$W/no-boot-ap.conf
R=$W/aprun; rm -rf "$R"; mkdir -p "$R"; OWNER_AP_CONF=$W/no-owner.conf; SSID=Bundle-CarPlay; PSK=""
STICK=$W/apstick; rm -rf "$STICK"; mkdir -p "$STICK"
printf 'ssid=Stick-CarPlay\r\npsk=stick-pass-123\r\nband=5\r\n' > "$STICK/iap2_ap.txt"
: > "$LOG"; c=$(conf_24)
[ "$c" = "$R/wpa_ap.conf" ] && command grep -q 'psk="stick-pass-123"' "$c" && command grep -q 'ssid="Stick-CarPlay"' "$c" && ok "conf_24: a release bundle (PSK empty) takes ssid/psk from iap2_ap.txt on the stick (CRLF ok)" || bad "conf_24 stick creds: '$c' $(cat "$LOG")"
c5=$(conf_5 5745 owner); command grep -q 'psk="stick-pass-123"' "$c5" && command grep -qx 'country=AU' "$c5" && ok "conf_5: the same stick passphrase on 5 GHz" || bad "conf_5 stick creds: $c5"
PSK=bundle-pass-123; printf 'band=2.4\n' > "$STICK/iap2_ap.txt"; c=$(conf_24)
command grep -q 'psk="bundle-pass-123"' "$c" && command grep -q 'ssid="Bundle-CarPlay"' "$c" && ok "conf_24: without psk= in iap2_ap.txt the bundle's passphrase is used" || bad "bundle fallback: $(command grep -E 'ssid|psk' "$c")"
STICK=""; PSK=""; rm -f "$R/wpa_ap.conf"; : > "$LOG"
c=$(conf_24) && bad "conf_24 produced a config with an empty passphrase" || ok "conf_24: no passphrase anywhere -> refused (fails)"
[ -z "$c" ] && [ ! -e "$R/wpa_ap.conf" ] && command grep -q 'no usable passphrase (0 chars from bundle' "$LOG" && ok "conf_24: refusal prints no path, writes no config, says how to fix it" || bad "refusal output: '$c' $(cat "$LOG")"
for k in ChangeMe-OwnerPSK change-me-carplay short12 'has"quote1' 01234567890123456789012345678901234567890123456789012345678901234; do
  PSK=$k; c=$(conf_24) && bad "conf_24 accepted passphrase '$k'"
done; ok "conf_24 refuses placeholder, too short, too long and quoted passphrases"
PSK=""; c5=$(conf_5 5745 owner) && bad "conf_5 produced a config without a passphrase" || { [ -z "$c5" ] && ok "conf_5 fails too when there is no usable passphrase" || bad "conf_5 printed '$c5'"; }
echo 'network={ psk="owner" }' > "$W/owner.conf"; OWNER_AP_CONF=$W/owner.conf; [ "$(conf_24)" = "$W/owner.conf" ] && ok "conf_24: the owner image's AP config is still used as is" || bad "owner conf ignored"
OWNER_AP_CONF=$W/no-owner.conf
# ap_start with no usable config leaves the running AP alone
rm -f "$R/ap_conf"; ap_pids(){ echo 4321; }; kill(){ echo "kill $*" >> "$W/apkills"; }; rm -f "$W/apkills"
out=$(ap_start); rc=$?
[ "$rc" != 0 ] && [ ! -e "$W/apkills" ] && echo "$out" | command grep -q 'no usable AP config' && ok "ap_start: no usable config -> the running AP supplicant is not killed, nothing started" || bad "ap_start: rc=$rc kills=$(cat "$W/apkills" 2>/dev/null) out=$out"
# item 6: ap_start falls back to the config that last went on air (conf_24_any), moved to 2.4 GHz
printf 'country=DK\nnetwork={\n    ssid="Saved-AP"\n    frequency=5745\n    psk="saved-pass-1"\n}\n' > "$W/saved-ap.conf"; BOOTAP=$W/saved-ap.conf
rm -f "$R/ap_conf" "$W/apkills" "$R/wpa_ap.conf"; ip(){ :; }; sleep(){ :; }
out=$(ap_start); rc=$?
[ -e "$W/apkills" ] && command grep -q 'frequency=2437' "$R/wpa_ap.conf" && command grep -q 'psk="saved-pass-1"' "$R/wpa_ap.conf" && ! command grep -q '^country=' "$R/wpa_ap.conf" && ok "ap_start: no stick/bundle passphrase -> the saved on-air config on 2437 MHz (conf_24_any)" || bad "ap_start saved fallback: kills=$(cat "$W/apkills" 2>/dev/null) out=$out"
unset -f ip sleep; BOOTAP=$W/no-boot-ap.conf; rm -f "$R/wpa_ap.conf"
apb=$(awk '/^ap_up\(\)/{p=1} p && /^}/{exit} p' "$TPL")
echo "$apb" | command grep -q '^    conf_24_any > "\$R/ap_conf"$' && ! echo "$apb" | command grep -q 'conf_24 > "\$R/ap_conf"' && ok "ap_up: the no-5-GHz branch uses conf_24_any too" || bad "ap_up no-5-GHz branch: $(echo "$apb" | command grep -n 'conf_24')"
unset -f ap_pids kill
command grep -q 'conf_5 "\$f" "\$v" > "\$R/ap_conf" || { L "no usable AP config' "$TPL" && ok "ap_up skips the 5 GHz probes when there is no usable passphrase" || bad "ap_up probes without a config"
PSK=not-a-real-key

# ---------------------------------------------------------------- one source for the advertised passphrase
need conf_creds ap_txt ap_gen_creds psk_usable ap_creds conf_24
R=$W/onerun; rm -rf "$R"; mkdir -p "$R"; OM=$W/oneom; rm -rf "$OM"; mkdir -p "$OM/iap2"
STICK=$W/onestick; rm -rf "$STICK"; mkdir -p "$STICK"; SSID=Bundle-CarPlay; PSK=bundle-pass-123; _vbt_name=""
ap_ssid(){ :; }; pidof(){ return 0; }
printf 'ssid=Stick-CarPlay\npsk=stick-pass-123\n' > "$STICK/iap2_ap.txt"
# (1) the owner image's hotspot config used as is: the phone gets ITS passphrase, not iap2_ap.txt's
printf 'network={\n    ssid="Owner-Hotspot"\n    mode=2\n    psk="owner-pass-1"\n}\n' > "$W/owner_ap.conf"; OWNER_AP_CONF=$W/owner_ap.conf
conf_24 > "$R/ap_conf"
ap_pids(){ echo 111; }; proc_conf(){ [ "$1" = 111 ] && echo "$W/owner_ap.conf"; }
ap_creds; [ "$AP_PSK/$AP_SSID" = "owner-pass-1/Owner-Hotspot" ] && ok "ap_creds: owner hotspot config on air -> its passphrase and name, not iap2_ap.txt's" || bad "owner on air: '$AP_SSID' (${#AP_PSK} chars) from $AP_SRC"
ap_pids(){ :; }
ap_creds; [ "$AP_PSK" = owner-pass-1 ] && ok "ap_creds: AP not up (yet) -> the config it is started from (\$R/ap_conf = the owner config)" || bad "owner via ap_conf: ${#AP_PSK} chars from $AP_SRC"
# our generated config: what is advertised equals what conf_24 put on air
OWNER_AP_CONF=$W/no-owner.conf; conf_24 > "$R/ap_conf"
ap_pids(){ echo 222; }; proc_conf(){ [ "$1" = 222 ] && cat "$R/ap_conf"; }
ap_creds; ap_gen_creds; [ "$AP_PSK" = "$GEN_PSK" ] && [ "$AP_PSK" = stick-pass-123 ] && [ "$AP_SSID" = Stick-CarPlay ] && ok "ap_creds: our AP from iap2_ap.txt -> the advertised passphrase is the one on air (= ap_gen_creds)" || bad "generated: ${#AP_PSK} vs ${#GEN_PSK} chars, '$AP_SSID'"
ap_pids(){ :; }; rm -f "$R/ap_conf"
ap_creds; [ "$AP_PSK" = stick-pass-123 ] && ok "ap_creds: no AP and no config yet -> what a generated config would carry (ap_gen_creds)" || bad "gen fallback: ${#AP_PSK} chars from $AP_SRC"
# (2) the deployed copy $OM/iap2/iap2_ap.txt when no stick is mounted; the stick still wins
printf 'ssid=Deployed-CarPlay\npsk=deployed-pass-1\n' > "$OM/iap2/iap2_ap.txt"
c=$(conf_24); command grep -q 'psk="stick-pass-123"' "$c" && ok "iap2_ap.txt: the stick's copy wins over the deployed one" || bad "stick precedence: $(command grep psk "$c")"
STICK=""; c=$(conf_24)
command grep -q 'psk="deployed-pass-1"' "$c" && command grep -q 'ssid="Deployed-CarPlay"' "$c" && ok "iap2_ap.txt: without a stick the deployed copy (\$OM/iap2/iap2_ap.txt) is used - first boot after deploy works" || bad "deployed fallback: $(command grep -E 'ssid|psk' "$c")"
[ "$(ap_txt)" = "$OM/iap2/iap2_ap.txt" ] && ok "ap_txt names the deployed copy when no stick has one" || bad "ap_txt: $(ap_txt)"
# (3) the owner's 260319 car: no owner config, baked PSK, no iap2_ap.txt -> unchanged
rm -f "$OM/iap2/iap2_ap.txt"; c=$(conf_24) && echo "$c" > "$R/ap_conf"
ap_pids(){ echo 333; }; proc_conf(){ [ "$1" = 333 ] && cat "$R/ap_conf"; }; ap_creds
command grep -q 'psk="bundle-pass-123"' "$c" && [ "$AP_PSK/$AP_SSID" = "bundle-pass-123/Bundle-CarPlay" ] && ok "baked-PSK car without iap2_ap.txt: the bundle's name/passphrase on air and advertised (as before)" || bad "baked path: '$AP_SSID' ${#AP_PSK} chars"
unset -f ap_ssid pidof ap_pids proc_conf

echo; [ "$fail" -eq 0 ] && echo "ALL PASS" || echo "SOME TESTS FAILED"
exit "$fail"
