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
sleep 0.3; echo "$wk" > "$R/pid"
stop_bridge; sleep 0.3
alive "$wk" && bad "stop_bridge: worker still running" || ok "stop_bridge stops the worker"
alive "$dh" && ok "stop_bridge spares 'iap2bt dhcpd' (the hotspot's DHCP server)" || bad "stop_bridge killed dhcpd"
[ -e "$R/pid" ] && bad "stop_bridge left the pid file (the keeper would restart the worker)" || ok "stop_bridge removes the pid file first"
# a stale pid file whose pid now belongs to something else
"$W/bin/other" -c /run/iap2bt/wpa_ap.conf & ot=$!
sleep 0.3; echo "$ot" > "$R/pid"; stop_bridge; sleep 0.3
alive "$ot" && ok "stop_bridge leaves a reused pid that is not the worker" || bad "stop_bridge killed an unrelated process from a stale pid file"
kill "$dh" "$ot" 2>/dev/null; wait 2>/dev/null

# ---------------------------------------------------------------- boot_cache_save
need boot_cache_save
CONF=$W/conf; BOOTC=$W/boot.conf; BOOTAP=$W/boot-ap.conf; TRIAL=$W/boot.trial; echo 2 > "$TRIAL"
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
rm -f "$R/pid" "$R/bootrun.pid"; run_keeper 6
[ -e "$W/started" ] && bad "keeper restarted a worker that was stopped (no pid file)" || ok "keeper leaves a stopped worker alone"
# b) the worker died: dead pid in the pid file -> restart
sh -c 'exit 0' & dead=$!; wait "$dead"; echo "$dead" > "$R/pid"; run_keeper 6
[ -e "$W/started" ] && ok "keeper restarts a worker that exited (exit 3 after a vbtd restart)" || bad "keeper did not restart a dead worker"
np=$(cat "$R/pid" 2>/dev/null); [ -n "$np" ] && [ "$np" != "$dead" ] && ok "keeper records the new worker's pid" || bad "keeper did not update the pid file"
pkill -f "$B/iap2bt" 2>/dev/null; kill "$np" 2>/dev/null
# c) bootrun still running -> the keeper stays out of its way
sleep 1000 & br=$!; echo "$br" > "$R/bootrun.pid"
sh -c 'exit 0' & dead=$!; wait "$dead"; echo "$dead" > "$R/pid"; run_keeper 6
[ -e "$W/started" ] && bad "keeper restarted the worker while bootrun runs" || ok "keeper waits while bootrun is alive"
kill "$br" 2>/dev/null; wait "$br" 2>/dev/null
# d) a stale bootrun.pid (bootrun gone) must not switch the watchdog off
sh -c 'exit 0' & gone=$!; wait "$gone"; echo "$gone" > "$R/bootrun.pid"; run_keeper 6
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

echo; [ "$fail" -eq 0 ] && echo "ALL PASS" || echo "SOME TESTS FAILED"
exit "$fail"
