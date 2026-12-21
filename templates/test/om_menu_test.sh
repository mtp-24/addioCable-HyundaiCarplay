#!/bin/sh
# Desk tests for the Owner menu port (third_party/ioniq5-mods/owner-menu/port-260319) under busybox
# sh, without a car: the helper service's request handler (token, parameter checks, /runfile),
# om_svc single instance, the star-button watcher (real press->release timing, switches, settings
# validation) and the log selection rules. Run in a Linux container as root:
#   docker run --rm -v "$PWD":/src:ro busybox:1.36 sh /src/templates/test/om_menu_test.sh \
#     /src/third_party/ioniq5-mods/owner-menu/port-260319
set -u
SRC=${1:?port-260319 dir}
W=$(mktemp -d); trap 'pkill -f "$W/" 2>/dev/null; rm -rf "$W" /media/usbT' EXIT
fail=0; ok(){ echo "PASS  $*"; }; bad(){ echo "FAIL  $*"; fail=1; }
waitfor(){ i=0; while [ $i -lt "${2:-30}" ]; do [ -s "$1" ] && return 0; sleep 0.1; i=$((i + 1)); done; return 1; }

P=$W/p; mkdir -p "$P"; cp "$SRC"/*.sh "$P/"
export OM=$W/om OM_MENU=$W/om/menu OM_MRUN=$W/run
mkdir -p "$OM/menu" "$OM/iap2" "$OM_MRUN"
M=$OM_MENU; R=$OM_MRUN

# ---------------------------------------------------------------- syntax / forbidden constructs
for f in "$SRC"/*.sh; do sh -n "$f" || bad "sh -n $(basename "$f")"; done; ok "every port script parses (sh -n)"
grep -n 'awk -v' "$SRC"/*.sh | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' > "$W/g" ; [ -s "$W/g" ] && bad "awk -v used (crashes on BusyBox 1.23): $(cat "$W/g")" || ok "no awk -v (BusyBox 1.23 on the car)"
grep -nw 'eval' "$SRC"/om_handler.sh "$SRC"/om_carplay.sh "$SRC"/om_svc.sh "$SRC"/om_starkey.sh "$SRC"/om_logs.sh "$SRC"/om_runfile.sh "$SRC"/om_popup.sh | grep -v ':[[:space:]]*#' > "$W/g"; [ -s "$W/g" ] && bad "eval in a request path: $(cat "$W/g")" || ok "no eval in the handler / helpers"
grep -n 'ttyS1' "$SRC"/*.sh | grep -v ':[[:space:]]*#' | grep -v '^[^:]*:[0-9]*:#' > "$W/g"; [ -s "$W/g" ] && bad "ttyS1 used: $(cat "$W/g")" || ok "nothing opens /dev/ttyS1 (no CAN writes, H3)"
grep -niE 'precond|rclimate|fastconfirm' "$SRC"/om_handler.sh "$SRC"/om_starkey.sh "$SRC"/home_260319.qml.in | sed 's/[[:space:]]#.*//; s/[[:space:]]\/\/.*//' | grep -iE ':[0-9]+:.*(precond|rclimate|fastconfirm)' > "$W/g"; [ -s "$W/g" ] && bad "dropped features still referenced: $(cat "$W/g")" || ok "no pre-conditioning / remote climate / fast-confirm code paths"
[ -f "$SRC/om_precond.sh" ] || [ -f "$SRC/om_rclimate.sh" ] || [ -f "$SRC/om_fastconfirm.sh" ] && bad "a dropped script is in the port" || ok "om_precond / om_rclimate / om_fastconfirm are not in the port"
[ "$(grep -c '@OM_TOKEN@' "$SRC/home_260319.qml.in")" = 1 ] && ok "the QML block has exactly one token placeholder" || bad "token placeholder count"
grep -q 'root.svc(path, query)' "$SRC/home_260319.qml.in" && ! grep -n '"http://127.0.0.1:8771' "$SRC/home_260319.qml.in" | grep -v 'return "http' | grep -q . \
  && ok "every QML request goes through svc() (adds ?t=<token>)" || bad "a QML request bypasses svc()"
grep -qiE 'AppPHEVModel|evBattery|charging|precond' "$SRC/home_260319.qml.in" && bad "EV/Ioniq-only content in the QML block" || ok "no EV / pre-conditioning content in the QML block"

# ---------------------------------------------------------------- handler: stubs
cat > "$P/om_popup.sh" <<EOF
#!/bin/sh
[ -f "$W/popup.slow" ] && sleep 2
[ -f "$W/popup.fail" ] && { echo fail >> "$W/popup.failed"; exit 1; }
printf '%s|%s|%s\n' "\$1" "\$2" "\$3" >> "$W/popup.calls"
EOF
cat > "$P/om_runfile.sh" <<EOF
#!/bin/sh
printf '%s\n' "\$1" >> "$W/run.calls"
EOF
up(){ cut -d. -f1 /proc/uptime; }
req(){ printf '%s\r\nHost: x\r\n\r\n' "$1" | sh "$P/om_handler.sh" 2>/dev/null | tr -d '\r'; }
code(){ req "$1" | head -n 1 | cut -d' ' -f2; }
body(){ req "$1" | sed '1,/^$/d'; }

[ "$(code "GET /status HTTP/1.1")" = 503 ] && ok "no token installed: 503 on every request" || bad "no token: $(code "GET /status HTTP/1.1")"
TOK=0123456789abcdef0123456789abcdef; echo "$TOK" > "$M/token"; chmod 600 "$M/token"
[ "$(code "GET /status HTTP/1.1")" = 403 ] && ok "missing token: 403" || bad "missing token: $(code "GET /status HTTP/1.1")"
[ "$(code "GET /status?t=0123456789abcdef0123456789abcdee HTTP/1.1")" = 403 ] && ok "wrong token: 403" || bad "wrong token accepted"
[ "$(code "GET /status?t=$TOK HTTP/1.1")" = 200 ] && ok "right token: 200" || bad "right token: $(code "GET /status?t=$TOK HTTP/1.1")"
[ "$(code "GET /status?t=$TOK&t= HTTP/1.1")" = 403 ] && ok "a second empty t= overrides (no first-match bypass)" || bad "t= override"
[ "$(code "GET /status?t=${TOK}x HTTP/1.1")" = 403 ] && ok "token with a suffix: 403" || bad "token suffix accepted"
[ "$(code "GET /status?t=* HTTP/1.1")" = 403 ] && ok "t=* (a glob) is not a wildcard" || bad "glob token accepted"
for pth in /state /carplay /notice /mode /phoneui /ssh /canlog /popup /files /exportlog /deletelog /clearlogs /usbpath /runfile /starkey /nonexistent; do
  c=$(code "GET $pth?op=status HTTP/1.1"); [ "$c" = 403 ] || bad "$pth without token: $c"
done; ok "every endpoint (and an unknown one) refuses a request without the token"
grep -q 'rejected' "$M/log/om_svc.log" && ok "rejections are logged" || bad "no rejection log line"
[ "$(code "POST /status?t=$TOK HTTP/1.1")" = 405 ] && ok "POST: 405" || bad "POST accepted"
[ "$(code "GET /nope?t=$TOK HTTP/1.1")" = 404 ] && ok "unknown path with token: 404" || bad "unknown path"
long=$(printf '%7000s' x | tr ' ' a); [ "$(code "GET /status?t=$TOK&x=$long HTTP/1.1")" = 414 ] && ok "URL over 6144 chars: 414" || bad "long URL"
c=$( (sleep 7; printf 'GET /status?t=%s HTTP/1.1\r\n' "$TOK") | sh "$P/om_handler.sh" | head -n 1 | cut -d' ' -f2 ); [ -z "$c" ] && ok "a client that sends nothing for 5 s is dropped" || bad "read timeout: got $c"

# /popup: ms digits only, clamped
pop(){ rm -f "$W/popup.calls"; code "GET /popup?t=$TOK&b64=$(printf 'Title\nBody' | base64 | tr -d '\n')&ms=$1 HTTP/1.1" > "$W/pc"; waitfor "$W/popup.calls" 30; cut -d'|' -f3 "$W/popup.calls" 2>/dev/null | tail -n 1; }
[ "$(pop 4000)" = 4000 ] && ok "/popup ms=4000 passed through" || bad "/popup ms=4000 -> $(pop 4000)"
[ "$(pop 200)" = 1000 ] && ok "/popup ms=200 clamped to 1000" || bad "/popup low clamp"
[ "$(pop 99999)" = 30000 ] && ok "/popup ms=99999 clamped to 30000" || bad "/popup high clamp"
[ "$(pop 123456)" = 6000 ] && ok "/popup ms of 6 digits -> default 6000" || bad "/popup long ms"
[ "$(pop '1;reboot')" = 6000 ] && ok "/popup ms='1;reboot' -> default (digits only)" || bad "/popup ms injection"
[ "$(pop '$(id)')" = 6000 ] && ok "/popup ms='\$(id)' -> default" || bad "/popup ms subst"
[ "$(pop '-5')" = 6000 ] && ok "/popup ms=-5 -> default" || bad "/popup negative"
[ "$(code "GET /popup?t=$TOK&b64=@@notb64 HTTP/1.1")" = 400 ] && ok "/popup with a non-base64 payload: 400" || bad "/popup bad b64"
grep -q '^Title|Body|' "$W/popup.calls" && ok "/popup title/body split" || bad "popup split: $(cat "$W/popup.calls")"

# /runfile: only a regular file whose real path is on a USB mount
mkdir -p /media/usbT/dir; printf '#!/bin/sh\necho hi\n' > /media/usbT/ok.sh; printf 'x\n' > "$W/outside.sh"
ln -sf "$W/outside.sh" /media/usbT/link-out.sh; ln -sf /etc/passwd /media/usbT/passwd
printf '/dev/sda1 /media/usbT vfat rw 0 0\n/dev/root / ext4 ro 0 0\n' > "$W/mounts"; export OM_PROC_MOUNTS=$W/mounts
run(){ rm -f "$W/run.calls"; code "GET /runfile?t=$TOK&b64=$(printf '%s' "$1" | base64 | tr -d '\n') HTTP/1.1"; }
[ "$(run file:///media/usbT/ok.sh)" = 200 ] && waitfor "$W/run.calls" 30 && [ "$(cat "$W/run.calls")" = /media/usbT/ok.sh ] && ok "/runfile: a file on the stick runs (resolved path handed over)" || bad "/runfile ok.sh"
[ "$(run /media/usbT/link-out.sh)" = 403 ] && ok "/runfile: a symlink on the stick pointing outside it: 403" || bad "/runfile symlink escape"
[ "$(run /media/usbT/passwd)" = 403 ] && ok "/runfile: a symlink to /etc/passwd: 403" || bad "/runfile passwd link"
[ "$(run "$W/outside.sh")" = 403 ] && ok "/runfile: a file outside the USB mounts: 403" || bad "/runfile outside"
[ "$(run /media/usbT/../../$W/outside.sh)" = 403 ] && ok "/runfile: ../ out of the stick: 403" || bad "/runfile dotdot"
[ "$(run /media/usbT/dir)" = 403 ] && ok "/runfile: a directory: 403" || bad "/runfile dir"
[ "$(run /media/usbTX/ok.sh)" = 403 ] && ok "/runfile: a sibling path with the mount as prefix (/media/usbTX): 403" || bad "/runfile prefix"
[ "$(run '/media/usbT/$(touch /tmp/pwned).sh')" = 403 ] && [ ! -e /tmp/pwned ] && ok "/runfile: \$(...) in the path is not run" || bad "/runfile command substitution"
sleep 0.3; [ ! -s "$W/run.calls" ] && ok "/runfile: nothing was handed to the runner for the refused paths" || bad "runner called: $(cat "$W/run.calls")"
printf '#!/bin/sh\n' > "/media/usbT/my file.sh"
[ "$(run 'file:///media/usbT/my%20file.sh')" = 200 ] && waitfor "$W/run.calls" 30 && [ "$(cat "$W/run.calls")" = "/media/usbT/my file.sh" ] && ok "/runfile: %20 decoded" || bad "/runfile %20"
[ "$(run 'file:///media/usbT/%6Fk.sh')" = 200 ] && ok "/runfile: any %XX decoded (%6F = o)" || bad "/runfile %6F"
[ "$(run 'file:///media/usbT/%2E%2E/%2E%2E/etc/passwd')" = 403 ] && ok "/runfile: %2E%2E decoded, then the path checks refuse ../" || bad "/runfile encoded dotdot"
[ "$(run 'file:///media/usbT/ok%zz.sh')" = 400 ] && ok "/runfile: %zz (not hex): 400" || bad "/runfile bad escape"
[ "$(run 'file:///media/usbT/ok%00.sh')" = 400 ] && ok "/runfile: %00: 400" || bad "/runfile %00"
[ "$(run 'file:///media/usbT/a\\x41.sh')" = 400 ] && ok "/runfile: a backslash in the path: 400 (no printf escapes)" || bad "/runfile backslash"
rm -f "$W/run.calls"
grep -q 'runfile refused' "$M/log/om_svc.log" && ok "/runfile refusals are logged" || bad "/runfile refusal log"
unset OM_PROC_MOUNTS

# /pagefull: the home screen found no free cell on the last menu page - logged, one pop-up until re-armed
[ "$(code "GET /pagefull?t=$TOK&n=0 HTTP/1.1")" = 400 ] && [ "$(code "GET /pagefull?t=$TOK&n=12 HTTP/1.1")" = 400 ] && [ "$(code "GET /pagefull?t=$TOK&n=1x HTTP/1.1")" = 400 ] && ok "/pagefull: n must be 1..9" || bad "pagefull n validation"
[ "$(code "GET /pagefull?n=2 HTTP/1.1")" = 403 ] && ok "/pagefull needs the token" || bad "pagefull without token"
pfl(){ grep -c 'last menu page is full' "$M/log/menu.log" 2>/dev/null; }
pfreset(){ rm -f "$R/pagefull.shown" "$R/pagefull.n" "$R/pagefull.fails" "$W/popup.calls" "$W/popup.failed" "$W/popup.fail" "$W/popup.slow"; }
pfreset; l0=$(pfl); b=$(body "GET /pagefull?t=$TOK&n=2 HTTP/1.1"); waitfor "$W/popup.calls" 30; waitfor "$R/pagefull.shown" 30
[ "$b" = noted ] && grep -q '^Owner menu|Owner menu: the last home-screen menu page is full - move an icon to another page to make room for Owner and Logs|' "$W/popup.calls" \
  && [ "$(pfl)" = $((l0 + 1)) ] && grep -q 'the last menu page is full - 2 of the Owner/Logs entries not shown' "$M/log/menu.log" && [ "$(cat "$R/pagefull.shown")" = shown ] \
  && ok "/pagefull: takes the marker -> 'noted', logged once, the pop-up shown, marker 'shown'" || bad "pagefull: $b $(cat "$W/popup.calls" 2>/dev/null)"
rm -f "$W/popup.calls"; b=$(body "GET /pagefull?t=$TOK&n=2 HTTP/1.1"); sleep 0.5
[ "$b" = already ] && [ ! -s "$W/popup.calls" ] && [ "$(pfl)" = $((l0 + 1)) ] && ok "/pagefull again, same count: 'already', no pop-up, no log line" || bad "second pagefull: $b, $(pfl) log lines"
b=$(body "GET /pagefull?t=$TOK&n=1 HTTP/1.1"); sleep 0.3
[ "$b" = already ] && [ ! -s "$W/popup.calls" ] && [ "$(pfl)" = $((l0 + 2)) ] && grep -q 'now 1 of the Owner/Logs entries not shown' "$M/log/menu.log" && ok "/pagefull with a changed count: 'already', logged, no pop-up" || bad "pagefull count change: $b, $(pfl) log lines"
# a slow pop-up that fails: "pending" while it is tried (never "already"), then the marker is given back
pfreset; : > "$W/popup.fail"; : > "$W/popup.slow"; b1=$(body "GET /pagefull?t=$TOK&n=1 HTTP/1.1"); sleep 0.5; b2=$(body "GET /pagefull?t=$TOK&n=1 HTTP/1.1")
waitfor "$W/popup.failed" 50; sleep 0.3
[ "$b1" = noted ] && [ "$b2" = pending ] && [ ! -e "$R/pagefull.shown" ] && ok "/pagefull while a slow pop-up is tried: 'pending'; after it fails the marker is given back" || bad "slow failing pop-up: $b1 / $b2, marker $(cat "$R/pagefull.shown" 2>/dev/null || echo none)"
rm -f "$W/popup.slow" "$W/popup.failed"; b=$(body "GET /pagefull?t=$TOK&n=1 HTTP/1.1"); waitfor "$W/popup.failed" 30; sleep 0.3
[ "$b" = noted ] && [ ! -e "$R/pagefull.shown" ] && [ "$(cat "$R/pagefull.fails")" = 2 ] && ok "/pagefull repeated after a failed pop-up: 'noted' again (second failure counted)" || bad "pagefull retry after failure: $b"
rm -f "$W/popup.fail" "$W/popup.calls"; b=$(body "GET /pagefull?t=$TOK&n=1 HTTP/1.1"); waitfor "$W/popup.calls" 30; waitfor "$R/pagefull.shown" 30
[ "$b" = noted ] && [ "$(grep -c 'last home-screen menu page is full' "$W/popup.calls" 2>/dev/null)" = 1 ] && [ "$(cat "$R/pagefull.shown")" = shown ] && ok "/pagefull: the pop-up works on the next repeat and is shown" || bad "pagefull shown after failures ($b)"
b=$(body "GET /pagefull?t=$TOK&n=1 HTTP/1.1"); [ "$b" = already ] && ok "/pagefull once shown: 'already' (the home screen stops repeating)" || bad "pagefull after shown: $b"
# three failed pop-ups: given up for this boot, logged once, answered "already"
pfreset; : > "$W/popup.fail"; l1=$(grep -c 'not trying again this boot' "$M/log/menu.log")
for i in 1 2 3; do rm -f "$W/popup.failed"; b=$(body "GET /pagefull?t=$TOK&n=1 HTTP/1.1"); [ "$b" = noted ] || bad "give-up round $i: $b"; waitfor "$W/popup.failed" 30; sleep 0.3; done
b=$(body "GET /pagefull?t=$TOK&n=1 HTTP/1.1"); rm -f "$W/popup.failed"; b2=$(body "GET /pagefull?t=$TOK&n=1 HTTP/1.1"); sleep 0.5
[ "$b" = already ] && [ "$b2" = already ] && [ "$(cat "$R/pagefull.shown")" = gave-up ] && [ ! -e "$W/popup.failed" ] \
  && [ "$(grep -c 'not trying again this boot' "$M/log/menu.log")" = $((l1 + 1)) ] && ok "/pagefull: after 3 failed pop-ups it gives up for this boot ('already', logged once, no 4th try)" || bad "pagefull give-up: $b / $b2, marker $(cat "$R/pagefull.shown" 2>/dev/null)"
pfreset
for i in 1 2 3 4; do body "GET /pagefull?t=$TOK&n=3 HTTP/1.1" > "$W/pf.$i" & done; wait; waitfor "$W/popup.calls" 30; sleep 0.5
[ "$(grep -c 'last home-screen menu page is full' "$W/popup.calls" 2>/dev/null)" = 1 ] && [ "$(cat "$W"/pf.? | grep -cx noted)" = 1 ] && [ "$(cat "$W"/pf.? | grep -cxE 'already|pending')" = 3 ] \
  && ok "/pagefull: 4 reports at once give one pop-up, one 'noted' (atomic marker)" || bad "concurrent pagefull: $(grep -c . "$W/popup.calls" 2>/dev/null) pop-ups, $(cat "$W"/pf.? | tr '\n' ' ')"
pfreset
# /carplay calls our bridge, /notice toggles our flag
printf '#!/bin/sh\necho "$1" >> %s\n' "$W/bridge.calls" > "$W/bridge.sh"; export OM_BRIDGE=$W/bridge.sh
[ "$(code "GET /carplay?t=$TOK&op=status HTTP/1.1")" = 200 ] && waitfor "$W/bridge.calls" 30 && grep -qx status "$W/bridge.calls" && ok "/carplay op=status runs iap2_bridge.sh status" || bad "/carplay status"
[ "$(code "GET /carplay?t=$TOK&op=rm%20-rf HTTP/1.1")" = 400 ] && ok "/carplay unknown op: 400" || bad "/carplay op validation"
code "GET /carplay?t=$TOK&op=autostart1 HTTP/1.1" >/dev/null; [ -f "$OM/iap2/autostart" ] && [ "$(cat "$OM/iap2/boot.trial")" = 0 ] && ok "/carplay autostart1: flag + trial reset" || bad "autostart1"
code "GET /carplay?t=$TOK&op=autostart0 HTTP/1.1" >/dev/null; [ ! -f "$OM/iap2/autostart" ] && ok "/carplay autostart0 clears the flag" || bad "autostart0"
code "GET /notice?t=$TOK&on=1 HTTP/1.1" >/dev/null; [ -f "$OM/iap2/notice_confirm" ] && ok "/notice on=1 sets notice_confirm" || bad "notice on"
code "GET /notice?t=$TOK&on=0 HTTP/1.1" >/dev/null; [ ! -f "$OM/iap2/notice_confirm" ] && ok "/notice on=0 clears it" || bad "notice off"
[ "$(code "GET /notice?t=$TOK&on=yes HTTP/1.1")" = 400 ] && ok "/notice on=yes: 400" || bad "notice validation"
# /mode: the wireless mode for the next boot ($OM/iap2/mode.conf, what payload.sh's markers and the bridge's wireless_mode() use)
sv(){ body "GET /state?t=$TOK HTTP/1.1" | tr ' ' '\n' | sed -n "s/^$1=//p"; }
for bad_m in "" AA CarPlay "aa%20" "both;reboot" "carplay&m=x" "../x" "%61a"; do
  c=$(code "GET /mode?t=$TOK&m=$bad_m HTTP/1.1"); [ "$c" = 400 ] || bad "/mode m='$bad_m': $c"
done
[ "$(code "GET /mode?t=$TOK HTTP/1.1")" = 400 ] && [ ! -e "$OM/iap2/mode.conf" ] && ok "/mode: anything but m=carplay|aa|both (case, spaces, ;, a 2nd m=, %-escapes, missing) is 400, nothing written" || bad "/mode whitelist"
[ "$(code "GET /mode?t=0123456789abcdef0123456789abcdee&m=aa HTTP/1.1")" = 403 ] && [ ! -e "$OM/iap2/mode.conf" ] && ok "/mode with a wrong token: 403, nothing written" || bad "/mode token"
mkdir -p "$W/sbin"; printf '#!/bin/sh\necho "$*" >> %s\n' "$W/chsmack.calls" > "$W/sbin/chsmack"; chmod +x "$W/sbin/chsmack"; OPATH=$PATH; PATH=$W/sbin:$PATH
rm -f "$W/popup.calls" "$W/chsmack.calls"; b=$(body "GET /mode?t=$TOK&m=aa HTTP/1.1"); waitfor "$W/popup.calls" 30
grep -q "^-a \* $OM/iap2/\.mode\.conf\." "$W/chsmack.calls" 2>/dev/null && ok "/mode: the new mode.conf gets Smack '*' before the rename (as payload.sh's open_smack)" || bad "/mode smack: $(cat "$W/chsmack.calls" 2>/dev/null)"
PATH=$OPATH
EM=$(printf '\342\200\224')
[ "$(cat "$OM/iap2/mode.conf")" = mode=aa ] && [ "$(stat -c %a/%u "$OM/iap2/mode.conf")" = 644/0 ] && [ -z "$(ls -A "$OM/iap2" | grep '^\.mode')" ] \
  && ok "/mode m=aa: mode.conf = 'mode=aa', root 644, no temporary left" || bad "/mode aa: $(cat "$OM/iap2/mode.conf" 2>/dev/null) $(stat -c %a/%u "$OM/iap2/mode.conf" 2>/dev/null) $(ls -A "$OM/iap2")"
[ "$b" = "Wireless mode: Android Auto $EM applies at the next Start" ] && grep -qx "Owner menu|Wireless mode: Android Auto $EM applies at the next Start|6000" "$W/popup.calls" \
  && ok "/mode, Start at boot off: the reply and the pop-up say 'Wireless mode: Android Auto - applies at the next Start'" || bad "/mode popup: $b / $(cat "$W/popup.calls" 2>/dev/null)"
: > "$OM/iap2/autostart"; rm -f "$W/popup.calls"; b=$(body "GET /mode?t=$TOK&m=aa HTTP/1.1"); waitfor "$W/popup.calls" 30; rm -f "$OM/iap2/autostart"
[ "$b" = "Wireless mode: Android Auto $EM applies at the next boot (or Start)" ] && grep -q "|Wireless mode: Android Auto $EM applies at the next boot (or Start)|" "$W/popup.calls" \
  && ok "/mode, Start at boot on: '... applies at the next boot (or Start)'" || bad "/mode autostart text: $b"
[ "$(sv mode)" = aa ] && [ "$(sv modestick)" = none ] && ok "/state: mode=aa modestick=none" || bad "/state mode: $(sv mode) $(sv modestick)"
i1=$(stat -c %i "$OM/iap2/mode.conf"); echo keep > "$W/mvictim"
code "GET /mode?t=$TOK&m=both HTTP/1.1" >/dev/null; i2=$(stat -c %i "$OM/iap2/mode.conf")
[ "$(cat "$OM/iap2/mode.conf")" = mode=both ] && [ "$i1" != "$i2" ] && ok "/mode m=both: replaced by a rename (a new inode), never rewritten in place" || bad "/mode both: $(cat "$OM/iap2/mode.conf") inode $i1/$i2"
rm -f "$OM/iap2/mode.conf"; ln -s "$W/mvictim" "$OM/iap2/mode.conf"
code "GET /mode?t=$TOK&m=carplay HTTP/1.1" >/dev/null
[ ! -L "$OM/iap2/mode.conf" ] && [ "$(cat "$OM/iap2/mode.conf")" = mode=carplay ] && [ "$(cat "$W/mvictim")" = keep ] && [ "$(sv mode)" = carplay ] \
  && ok "/mode m=carplay: writes mode=carplay (the file stays), a symlink there is replaced, not written through" || bad "/mode carplay: $(ls -l "$OM/iap2/mode.conf") victim=$(cat "$W/mvictim")"
# what the bridge's wireless_mode() resolves from the same mode.conf (no stick): /state reports the same
TPLF=$SRC/../../../../templates/iap2_bridge.sh.in
if [ -f "$TPLF" ]; then
  wmf=$(awk '/^wireless_mode\(\)\{/{p=1} p{print} p && /^\}/{exit}' "$TPLF")
  same=1
  for v in aa AA android-auto android_auto androidauto both BOTH all ALL carplay CP cp bogus "" " aa " "aa\r"; do
    printf 'mode=%b\n' "$v" > "$OM/iap2/mode.conf"
    want=$( eval "$wmf"; usb_mounts(){ :; }; wireless_mode ); got=$(sv mode)
    [ "$want" = "$got" ] || { same=0; bad "mode '$v': bridge $want, menu $got"; }
  done
  [ "$same" = 1 ] && ok "/state mode= matches the bridge's wireless_mode() for 15 spellings (aliases, case, blanks, CR, unknown, empty)"
else echo "SKIP  bridge template not found at $TPLF"; fi
echo mode=aa > "$OM/iap2/mode.conf"
# a stick's iap2_mode.conf overrides: reported, and the reply says so
export OM_PROC_MOUNTS=$W/mounts   # /media/usbT as the stick (from the /runfile tests)
printf 'mode=both\r\n' > /media/usbT/iap2_mode.conf
[ "$(sv mode)" = aa ] && [ "$(sv modestick)" = both ] && ok "/state: a stick iap2_mode.conf is reported as modestick=both (saved mode=aa kept)" || bad "/state stick: $(sv mode)/$(sv modestick)"
b=$(body "GET /mode?t=$TOK&m=carplay HTTP/1.1")
case "$b" in "Wireless mode: CarPlay $EM applies at the next Start - but the USB stick's iap2_mode.conf (CarPlay + Android Auto) overrides it while it is plugged in") ok "/mode with a stick override: saved, and the reply says the stick overrides it" ;; *) bad "/mode stick reply: $b" ;; esac
[ "$(cat "$OM/iap2/mode.conf")" = mode=carplay ] && [ "$(cat /media/usbT/iap2_mode.conf | tr -d '\r')" = mode=both ] && ok "  ...mode.conf written, the stick file left alone" || bad "stick override write"
printf 'mode=\n' > /media/usbT/iap2_mode.conf; [ "$(sv modestick)" = none ] && ok "/state: a stick iap2_mode.conf without a value does not override (as wireless_mode())" || bad "empty stick mode: $(sv modestick)"
rm -f /media/usbT/iap2_mode.conf
mv "$OM/iap2" "$OM/iap2.away"; b=$(body "GET /mode?t=$TOK&m=aa HTTP/1.1"); mv "$OM/iap2.away" "$OM/iap2"
case "$b" in *"not installed"*) [ "$(cat "$OM/iap2/mode.conf")" = mode=carplay ] && ok "/mode without addioCable installed: says so, nothing written" || bad "not installed wrote" ;; *) bad "/mode not installed: $b" ;; esac
grep -q 'wireless mode: aa (from the next boot / Start)' "$M/log/om_svc.log" && ok "/mode is logged" || bad "/mode log"
# a directory, or a link to one, at mode.conf: replaced by a regular file (mv -T), its target untouched
mkdir -p "$W/mvdir"; echo keep > "$W/mvdir/f"
rm -f "$OM/iap2/mode.conf"; mkdir -p "$OM/iap2/mode.conf/sub"; code "GET /mode?t=$TOK&m=both HTTP/1.1" >/dev/null
[ -f "$OM/iap2/mode.conf" ] && [ "$(cat "$OM/iap2/mode.conf")" = mode=both ] && ok "/mode: a directory at mode.conf is replaced by the file" || bad "/mode dir: $(ls -la "$OM/iap2" | tr '\n' ' ')"
rm -rf "$OM/iap2/mode.conf"; ln -s "$W/mvdir" "$OM/iap2/mode.conf"; code "GET /mode?t=$TOK&m=aa HTTP/1.1" >/dev/null
[ -f "$OM/iap2/mode.conf" ] && [ ! -L "$OM/iap2/mode.conf" ] && [ "$(cat "$OM/iap2/mode.conf")" = mode=aa ] && [ "$(ls -A "$W/mvdir")" = f ] && [ -z "$(ls -A "$OM/iap2" | grep '^\.mode')" ] \
  && ok "/mode: a link to a directory at mode.conf is replaced, the directory untouched, no temporary left" || bad "/mode dirlink: $(ls -la "$OM/iap2" "$W/mvdir" | tr '\n' ' ')"
rm -f "$OM/iap2/mode.conf"
# /phoneui: the phone-screen edits (popup_bind + bt_ui_bind), off while $OM/iap2/noui exists
for bad_v in "" 2 yes "1;x"; do c=$(code "GET /phoneui?t=$TOK&on=$bad_v HTTP/1.1"); [ "$c" = 400 ] || bad "/phoneui on='$bad_v': $c"; done
[ ! -e "$OM/iap2/noui" ] && ok "/phoneui: on= other than 0/1 is 400, nothing changed" || bad "/phoneui validation"
[ "$(sv phoneui)" = on ] && [ "$(sv phoneuiforced)" = none ] && ok "/state: phoneui=on phoneuiforced=none by default" || bad "phoneui default"
b=$(body "GET /phoneui?t=$TOK&on=0 HTTP/1.1")
[ -f "$OM/iap2/noui" ] && [ "$(sv phoneui)" = off ] && [ "$b" = "phone-screen edits: off (applies at the next Start)" ] && ok "/phoneui on=0: creates \$OM/iap2/noui (the file ui_off_reason checks), state off" || bad "/phoneui off: $b"
b=$(body "GET /phoneui?t=$TOK&on=1 HTTP/1.1")
[ ! -e "$OM/iap2/noui" ] && [ "$(sv phoneui)" = on ] && [ "$b" = "phone-screen edits: on (applies at the next Start)" ] && ok "/phoneui on=1: removes it, state on" || bad "/phoneui on: $b"
: > /media/usbT/iap2_noui
[ "$(sv phoneuiforced)" = stick ] && ok "/state: iap2_noui on a stick -> phoneuiforced=stick" || bad "phoneui stick state"
b=$(body "GET /phoneui?t=$TOK&on=1 HTTP/1.1")
case "$b" in *"iap2_noui on the USB stick keeps them off"*) [ -f /media/usbT/iap2_noui ] && ok "/phoneui with a stick iap2_noui: the reply says it is forced off; the stick file is left alone" || bad "stick noui removed" ;; *) bad "/phoneui stick reply: $b" ;; esac
rm -f /media/usbT/iap2_noui "$OM/iap2/noui"
echo keep > "$W/nvictim"; ln -s "$W/nvictim" "$OM/iap2/noui"; code "GET /phoneui?t=$TOK&on=0 HTTP/1.1" >/dev/null
[ -f "$OM/iap2/noui" ] && [ ! -L "$OM/iap2/noui" ] && [ "$(cat "$W/nvictim")" = keep ] && ok "/phoneui on=0: a symlink at noui is replaced, not written through" || bad "/phoneui symlink: victim=$(cat "$W/nvictim")"
rm -f "$OM/iap2/noui"
unset OM_PROC_MOUNTS
if [ -f "$TPLF" ]; then
  uor=$(awk '/^ui_off_reason\(\)\{/{p=1} p{print} p && /^\}/{exit}' "$TPLF")
  code "GET /phoneui?t=$TOK&on=0 HTTP/1.1" >/dev/null; r0=$( eval "$uor"; usb_mounts(){ :; }; ui_off_reason )
  code "GET /phoneui?t=$TOK&on=1 HTTP/1.1" >/dev/null; r1=$( eval "$uor"; usb_mounts(){ :; }; ui_off_reason; echo "rc=$?" )
  [ "$r0" = "$OM/iap2/noui" ] && [ "$r1" = rc=1 ] && ok "the bridge's ui_off_reason() sees /phoneui's flag: off -> noui, on -> nothing (popup_bind + bt_ui_bind run)" || bad "ui_off_reason: '$r0' '$r1'"
fi
rm -f "$OM/iap2/noui"
# CarPlay Start/Stop, one at a time (L9): a double tap gets "busy", the lock goes when the run ends
printf '#!/bin/sh\necho "$1 start" >> %s\n[ -d %s/carplay.busy ] && echo "$1 locked" >> %s\nsleep 2\necho "$1 end" >> %s\n' "$W/cp.calls" "$R" "$W/cp.calls" "$W/cp.calls" > "$W/bridge.sh"
rm -f "$W/cp.calls"; b1=$(body "GET /carplay?t=$TOK&op=on HTTP/1.1"); b2=$(body "GET /carplay?t=$TOK&op=off HTTP/1.1")
case "$b1" in *starting*) case "$b2" in "busy for "[0-9]*" s - "*"restart the head unit if it seems stuck") ok "/carplay: a second tap while Start runs answers busy, with the holder's age ($b2)" ;; *) bad "double tap not refused: $b2" ;; esac ;; *) bad "first tap: $b1" ;; esac
sleep 0.3; [ -d "$R/carplay.busy" ] && sh "$P/om_carplay.sh" busy && ok "om_carplay busy: the lock is held by the live run (pid + cmdline)" || bad "lock not held: $(ls "$R")"
i=0; while [ $i -lt 50 ] && [ -d "$R/carplay.busy" ]; do sleep 0.1; i=$((i + 1)); done
[ ! -d "$R/carplay.busy" ] && [ "$(tr '\n' ' ' < "$W/cp.calls")" = "on start on locked on end " ] && ok "/carplay: Start ran once, holding the lock, which is released at its end" || bad "carplay run: $(tr '\n' ' ' < "$W/cp.calls" 2>/dev/null), lock=$(ls -d "$R/carplay.busy" 2>/dev/null)"
rm -f "$W/cp.calls"; b3=$(body "GET /carplay?t=$TOK&op=off HTTP/1.1"); waitfor "$W/cp.calls" 30
case "$b3" in *stopping*) grep -q '^off start' "$W/cp.calls" && ok "/carplay: after the run a new tap works (Stop)" || bad "stop after release" ;; *) bad "stop after release: $b3" ;; esac
i=0; while [ $i -lt 50 ] && [ -d "$R/carplay.busy" ]; do sleep 0.1; i=$((i + 1)); done
sh -c 'exit 0' & dp=$!; wait $dp; mkdir -p "$R/carplay.busy"; echo "$dp" > "$R/carplay.busy/pid"
sh "$P/om_carplay.sh" busy && bad "a dead pid counts as busy" || ok "om_carplay busy: a lock whose pid is gone is stale"
sleep 30 & op=$!; echo "$op" > "$R/carplay.busy/pid"
sh "$P/om_carplay.sh" busy && bad "another process's pid counts as busy" || ok "om_carplay busy: a lock naming another process (cmdline) is stale"
rm -f "$W/cp.calls"; b4=$(body "GET /carplay?t=$TOK&op=off HTTP/1.1"); kill $op 2>/dev/null
case "$b4" in *stopping*) ok "/carplay: a stale lock is taken over" ;; *) bad "stale takeover: $b4" ;; esac
i=0; while [ $i -lt 50 ] && [ -d "$R/carplay.busy" ]; do sleep 0.1; i=$((i + 1)); done
sh -c 'sleep 30; :' om_carplay.sh & hp=$!; sleep 0.2; mkdir -p "$R/carplay.busy"; echo "$hp" > "$R/carplay.busy/pid"
touch -d "$(date -d "@$(( $(date +%s) - 425 ))" '+%Y-%m-%d %H:%M:%S')" "$R/carplay.busy"
b5=$(body "GET /carplay?t=$TOK&op=on HTTP/1.1"); kill "$hp" 2>/dev/null; rm -rf "$R/carplay.busy"
case "$b5" in "busy for 7 min - "*) ok "/carplay busy: a lock held for 7 min says so ($b5)" ;; *) bad "busy age in minutes: $b5" ;; esac
mkdir -p "$R/carplay.busy"; sh "$P/om_carplay.sh" busy && ok "om_carplay busy: a lock just taken (no pid yet) counts as busy" || bad "fresh lock without pid"
touch -d "2020-01-01 00:00:00" "$R/carplay.busy"; sh "$P/om_carplay.sh" busy && bad "old pid-less lock busy" || ok "om_carplay busy: a pid-less lock older than 10 s is stale"
rm -rf "$R/carplay.busy"
unset OM_BRIDGE
st=$(body "GET /state?t=$TOK HTTP/1.1"); case "$st" in "carplay=off autostart=off notice=off mode=carplay modestick=none phoneui=on phoneuiforced=none ssh=off canlog=off star=off short=off long=off starwatch=off sshnet="*) ok "/state: one line of key=value ($st)" ;; *) bad "/state: $st" ;; esac

# /starkey
[ "$(code "GET /starkey?t=$TOK&set=;reboot HTTP/1.1")" = 400 ] && ok "/starkey set=<other>: 400" || bad "starkey set validation"
code "GET /starkey?t=$TOK&set=short_on HTTP/1.1" >/dev/null; [ -f "$M/star/short" ] && ok "/starkey set=short_on writes the flag file" || bad "starkey short_on"
code "GET /starkey?t=$TOK&set=short_off HTTP/1.1" >/dev/null; [ ! -f "$M/star/short" ] && ok "/starkey set=short_off removes it" || bad "starkey short_off"
[ "$(code "GET /starkey?t=$TOK&wait=1x HTTP/1.1")" = 400 ] && ok "/starkey wait=1x: 400" || bad "starkey wait validation"
[ "$(body "GET /starkey?t=$TOK&wait=-1 HTTP/1.1")" = "0 99999 none" ] && ok "/starkey wait=-1 answers at once" || bad "wait=-1: $(body "GET /starkey?t=$TOK&wait=-1 HTTP/1.1")"
echo "3 $(up) evil;id" > "$R/star.n"; b=$(body "GET /starkey?t=$TOK&wait=2 HTTP/1.1"); case "$b" in "3 "*" none") ok "/starkey: a count change answers, an unknown kind is reported as none" ;; *) bad "starkey kind: $b" ;; esac
echo "4 $(up) carplay" > "$R/star.n"
( sleep 2; echo "5 $(up) carplay" > "$R/star.n" ) &
t0=$(date +%s); b=$(body "GET /starkey?t=$TOK&wait=4 HTTP/1.1"); t1=$(date +%s)
case "$b" in "5 "*" carplay") [ $((t1 - t0)) -ge 1 ] && [ $((t1 - t0)) -le 4 ] && ok "/starkey long poll returns at the next press ($((t1 - t0)) s)" || bad "long poll timing $((t1 - t0))" ;; *) bad "long poll: $b" ;; esac

b=$(body "GET /starkey?t=$TOK&wait=-1 HTTP/1.1"); a=$(echo "$b" | cut -d' ' -f2); [ "$a" -ge 0 ] && [ "$a" -le 3 ] && ok "/starkey: the press age is counted on uptime ($a s)" || bad "uptime age: $b"
echo "6 $(( $(up) + 500 )) carplay" > "$R/star.n"; b=$(body "GET /starkey?t=$TOK&wait=-1 HTTP/1.1"); [ "$(echo "$b" | cut -d' ' -f2)" = 99999 ] && ok "/starkey: a stamp from the future (older boot) reads as no recent press" || bad "future stamp: $b"
mkdir "$R/starwait.lock"; sleep 30 & lp=$!; echo "$lp" > "$R/starwait.lock/pid"
t0=$(date +%s); b=$(body "GET /starkey?t=$TOK&wait=6 HTTP/1.1"); t1=$(date +%s)
[ $((t1 - t0)) -ge 1 ] && [ $((t1 - t0)) -le 3 ] && ok "/starkey: lock held by another waiter -> answers after a 1 s pause (no tight loop)" || bad "busy lock answered in $((t1 - t0)) s"
kill "$lp" 2>/dev/null; rm -rf "$R/starwait.lock"
# boot trial: an authenticated /state resets it, a rejected one does not
echo 2 > "$M/boot.trial"; code "GET /state HTTP/1.1" >/dev/null; [ "$(cat "$M/boot.trial")" = 2 ] && ok "boot trial: /state without the token leaves the count" || bad "trial reset without token"
code "GET /state?t=$TOK HTTP/1.1" >/dev/null; [ "$(cat "$M/boot.trial")" = 0 ] && [ ! -e "$M/boot.trial.new" ] && ok "boot trial: the home screen's authenticated /state resets it to 0" || bad "trial not reset: $(cat "$M/boot.trial")"
code "GET /status?t=$TOK HTTP/1.1" >/dev/null; echo 1 > "$M/boot.trial"; code "GET /status?t=$TOK HTTP/1.1" >/dev/null; [ "$(cat "$M/boot.trial")" = 1 ] && ok "boot trial: only /state counts as proof (not /status)" || bad "status reset trial"
# request line read is capped
huge=$(printf '%9000s' x | tr ' ' a); c=$(printf 'GET /%s HTTP/1.1\r\n' "$huge" | sh "$P/om_handler.sh" | head -n 1 | cut -d' ' -f2); [ "$c" = 414 ] && ok "request line over 8 KB: read stops at 8192 bytes, 414" || bad "huge line: $c"

# logs: delete only menu files, never addioCable's, no traversal
mkdir -p "$M/log" "$M/can"; echo a > "$OM/iap2-bridge-on.log"; echo b > "$M/log/x.log"; echo c > "$M/can/c1.txt"; echo d > "$W/victim"
printf 'iap2-bridge-on.log\nmenu/log/x.log\nmenu/../../victim\nmenu/can/c1.txt\n/etc/passwd\n' | base64 | tr -d '\n' > "$W/sel"
body "GET /deletelog?t=$TOK&b64=$(cat "$W/sel") HTTP/1.1" > "$W/delout"
[ -f "$OM/iap2-bridge-on.log" ] && [ ! -f "$M/log/x.log" ] && [ ! -f "$M/can/c1.txt" ] && [ -f "$W/victim" ] && ok "/deletelog: menu logs deleted, CarPlay log and ../ target kept ($(cat "$W/delout"))" || bad "deletelog: $(cat "$W/delout")"
mkdir -p /media/usbT; export OM_PROC_MOUNTS=$W/mounts; echo s > "$OM/secret.conf"; echo l > "$OM/iap2-x.log"
printf 'secret.conf\niap2-x.log\n' | base64 | tr -d '\n' > "$W/sel"
body "GET /exportlog?t=$TOK&b64=$(cat "$W/sel") HTTP/1.1" > "$W/expout"
d=$(ls -d /media/usbT/owner-logs-* | tail -n 1); [ -f "$d/iap2-x.log" ] && [ ! -f "$d/secret.conf" ] && ok "/exportlog: top-level files must be *.log (secret.conf not copied)" || bad "exportlog: $(cat "$W/expout"); $(ls "$d")"
unset OM_PROC_MOUNTS
body "GET /files?t=$TOK HTTP/1.1" | grep -q '^iap2-bridge-on.log 2$' && ok "/files lists name + size" || bad "/files: $(body "GET /files?t=$TOK HTTP/1.1")"

# ---------------------------------------------------------------- om_svc: one instance, stale pid files
mkdir -p "$W/bin"; printf '#!/bin/sh\nwhile :; do sleep 1; done\n' > "$W/bin/socat"; chmod +x "$W/bin/socat"
OPATH=$PATH; export PATH=$W/bin:$PATH
rm -f "$M/token"; sh "$P/om_svc.sh" start >/dev/null 2>&1; [ $? -ne 0 ] && [ "$(sh "$P/om_svc.sh" state)" = off ] && ok "om_svc does not start without a token" || bad "om_svc started without a token"
echo "$TOK" > "$M/token"
sleep 30 & other=$!; echo "$other" > "$R/svc.pid"
sh "$P/om_svc.sh" start >/dev/null; sleep 0.5; p1=$(cat "$R/svc.pid")
[ "$p1" != "$other" ] && kill -0 "$other" 2>/dev/null && ok "om_svc: a stale pid file naming another process is cleared, that process is left alone" || bad "stale svc pid"
tr '\0' ' ' < "/proc/$p1/cmdline" | grep -q 'TCP-LISTEN:8771,bind=127.0.0.1,' && ok "om_svc listens on 127.0.0.1 only (socat bind=127.0.0.1)" || bad "socat args: $(tr '\0' ' ' < "/proc/$p1/cmdline")"
sh "$P/om_svc.sh" start >/dev/null; [ "$(cat "$R/svc.pid")" = "$p1" ] && [ "$(pgrep -f "$W/bin/socat" | wc -l)" = 1 ] && ok "om_svc: a second start keeps the single instance" || bad "second om_svc instance"
sh "$P/om_svc.sh" stop >/dev/null; sleep 0.5; ! kill -0 "$p1" 2>/dev/null && [ "$(sh "$P/om_svc.sh" state)" = off ] && ok "om_svc stop ends it" || bad "om_svc stop"
kill "$other" 2>/dev/null; export PATH=$OPATH

# ---------------------------------------------------------------- star button: timing + switches
cat > "$W/dbus-send" <<EOF
#!/bin/sh
echo "\$*" >> "$W/send.calls"
EOF
chmod +x "$W/dbus-send"
# a fake dbus-monitor: one scripted sequence ($W/mon.seq) on its first run, idle afterwards. The byte
# sequences are the ones recorded on the car (2026-12-21): wheel star NotifyKeySWRCEvent 02 01 ff /
# 02 03 ff (held ~1 s, sent by the car) / 02 02 ff; panel star NotifyKeyFrontPannelEvent 17 01 01 /
# 17 03 03 / 17 02 02
cat > "$W/dbus-monitor" <<EOF
#!/bin/sh
[ -e "$W/mon.done" ] && exec sleep 60
: > "$W/mon.done"; echo "\$*" > "$W/mon.args"
sig(){ echo "signal time=1 sender=:1.5 -> destination=(null destination) serial=9 path=/Can; interface=com.lge.car.micom.can; member=\$1"; echo "   array of bytes ["; echo "      \$2"; echo "   ]"; sleep 0.15; }
w(){ sig NotifyKeySWRCEvent "\$1"; }; p(){ sig NotifyKeyFrontPannelEvent "\$1"; }
wshort(){ w "02 01 ff"; w "02 02 ff"; sleep 0.3; }; whold(){ w "02 01 ff"; sleep 0.3; w "02 03 ff"; sleep 0.3; w "02 02 ff"; sleep 0.3; }
pshort(){ p "17 01 01"; p "17 02 02"; sleep 0.3; }; phold(){ p "17 01 01"; sleep 0.3; p "17 03 03"; sleep 0.3; p "17 02 02"; sleep 0.3; }
SD=$M/star
. "$W/mon.seq"
echo end > "$W/mon.end"
exec sleep 60
EOF
chmod +x "$W/dbus-monitor"
cat > "$W/mon.seq" <<'EOF'
wshort                                   # 1: feature off            -> nothing
: > $SD/enabled; wshort                  # 2: on, short switch off   -> nothing
: > $SD/short; wshort; wshort; wshort    # 3: three wheel shorts     -> 3 x play/pause
whold                                    # 4: hold, long switch off  -> nothing (and no short)
: > $SD/long; whold                      # 5: wheel hold             -> 1 x open CarPlay, no short
w "06 01 ff"; w "06 02 ff"; w "09 01 ff"; w "09 02 ff"; sleep 0.3   # 6: other wheel keys -> nothing
w "02 02 ff"; w "02 03 ff"; sleep 0.3   # 7: up / 03 without a down  -> nothing
pshort; pshort; pshort                   # 8: three panel shorts     -> 3 x play/pause
phold                                    # 9: panel hold             -> 1 x open CarPlay, no short
w "02 01 ff"; sleep 0.3; w "02 03 ff"; w "02 03 ff"; sleep 0.3; w "02 02 ff"; sleep 0.3   # 10: a second 03 in one press -> still 1 long
rm -f $SD/short; wshort; pshort          # 11: short off again       -> nothing
EOF
export OM_DBUS_SEND=$W/dbus-send OM_DBUS_MONITOR=$W/dbus-monitor
rm -f "$M/star/enabled" "$M/star/short" "$M/star/long" "$W/send.calls" "$M/star/settings.conf"
setsid sh "$P/om_starkey.sh" watch </dev/null >/dev/null 2>&1 &
waitfor "$W/mon.end" 300 || bad "fake dbus-monitor did not finish"
sleep 0.5
sq=$(sed -e 's/.*ControllPlaybackFromAssistant.*/S/' -e 's/.*goToPPScreen.*/L/' "$W/send.calls" 2>/dev/null | tr -d '\n')
[ "$sq" = SSSLSSSLL ] && ok "star: wheel 3 shorts -> 3 play/pause, wheel hold -> 1 open CarPlay (no short), panel the same, a repeated 03 -> one long; switches, other keys and stray up/03 do nothing" || bad "star actions: '$sq' $(cat "$W/send.calls" 2>/dev/null)"
grep -q "member='NotifyKeySWRCEvent'" "$W/mon.args" && grep -q "member='NotifyKeyFrontPannelEvent'" "$W/mon.args" && ok "star watcher: one dbus-monitor for both signals (steering wheel and panel)" || bad "monitor args: $(cat "$W/mon.args")"
sed -n 1p "$W/send.calls" | grep -q -- '--session .*--dest=com.lge.hkmc.avn.appprojection /com/lge/hkmc/avn/appprojection com.lge.hkmc.avn.appfunc.appInterface.ControllPlaybackFromAssistant int32:20' \
  && ok "star short -> play/pause: AppProjection ControllPlaybackFromAssistant(20)" || bad "short action: $(sed -n 1p "$W/send.calls")"
grep -q 'ignored (star button off)' "$M/log/starkey.log" && grep -q 'wheel star short press - short action off' "$M/log/starkey.log" && grep -q 'wheel star long press - long action off' "$M/log/starkey.log" \
  && ok "star: the off switches are logged per press, with the source" || bad "starkey log: $(cat "$M/log/starkey.log")"
wp=$(cat "$R/star.pid" 2>/dev/null); [ "$(sh "$P/om_starkey.sh" state | sed 's/.*starwatch=//')" = on ] && ok "star: watcher tracked by its pid file (state: starwatch=on)" || bad "starwatch state"
sh "$P/om_starkey.sh" off >/dev/null; sleep 0.5
! kill -0 "$wp" 2>/dev/null && ! pgrep -f "$W/dbus-monitor" >/dev/null && [ ! -f "$M/star/enabled" ] && ok "star off: watcher and its dbus-monitor stopped, flag removed" || bad "star off left processes"
# a stale pid file is not trusted
sleep 30 & sp=$!; echo "$sp" > "$R/star.pid"
[ "$(sh "$P/om_starkey.sh" state | sed 's/.*starwatch=//')" = off ] && ok "star: a pid file naming another process reads as not running" || bad "stale star pid trusted"
sh "$P/om_starkey.sh" stop-watch; kill -0 "$sp" 2>/dev/null && ok "star stop-watch never kills a process its pid file only claims" || bad "stop-watch killed an unrelated process"
kill "$sp" 2>/dev/null
# the sources are switched separately (settings.conf, read when the watcher starts)
for src in wheel panel; do
  printf '%s_star=0\n' "$src" > "$M/star/settings.conf"; rm -f "$W/mon.done" "$W/mon.end" "$W/send.calls"
  printf ': > $SD/enabled; : > $SD/short; : > $SD/long\nwshort; whold; pshort; phold\n' > "$W/mon.seq"
  setsid sh "$P/om_starkey.sh" watch </dev/null >/dev/null 2>&1 &
  waitfor "$W/mon.end" 100; sleep 0.5
  sq=$(sed -e 's/.*ControllPlaybackFromAssistant.*/S/' -e 's/.*goToPPScreen.*/L/' "$W/send.calls" 2>/dev/null | tr -d '\n')
  [ "$sq" = SL ] && grep -q "$src star 0x[0-9a-f]*: off" "$M/log/starkey.log" && ok "star: ${src}_star=0 -> only the other star acts (short + long)" || bad "${src}_star=0: '$sq'"
  sh "$P/om_starkey.sh" off >/dev/null; sleep 0.3
done
rm -f "$M/star/settings.conf" "$M/star/short" "$M/star/long"
# settings are validated, never evaluated
rm -f "$W/send.calls"
printf 'pp_dest=evil;touch /tmp/pwn2\npp_action=20 ; reboot\npp_member=$(id)\nlong_ms=abc\n' > "$M/star/settings.conf"
sh "$P/om_starkey.sh" test-short >/dev/null 2>&1
grep -q -- '--dest=com.lge.hkmc.avn.appprojection .*ControllPlaybackFromAssistant int32:20$' "$W/send.calls" && [ ! -e /tmp/pwn2 ] && ok "star settings: invalid values fall back to the defaults (nothing evaluated)" || bad "settings validation: $(cat "$W/send.calls")"
rm -f "$W/send.calls"; printf 'pp_method=swrc\n' > "$M/star/settings.conf"; sh "$P/om_starkey.sh" test-short >/dev/null 2>&1
[ ! -s "$W/send.calls" ] && ok "star swrc: no key bytes configured -> nothing sent" || bad "swrc sent without bytes"
printf 'pp_method=swrc\nswrc_press=1,2,3\nswrc_release=1,2,0\n' > "$M/star/settings.conf"; sh "$P/om_starkey.sh" test-short >/dev/null 2>&1
grep -q -- '--system .*TestNotifyKeySWRCEvent array:byte:1,2,3' "$W/send.calls" && grep -q 'array:byte:1,2,0' "$W/send.calls" && ok "star swrc: press + release via micommanager TestNotifyKeySWRCEvent (system bus)" || bad "swrc: $(cat "$W/send.calls")"
for bad_ in 'swrc_press=2,1,255\nswrc_release=6,2,255' 'swrc_press=6,1,255\nswrc_release=02,2,255'; do
  rm -f "$W/send.calls"; printf "pp_method=swrc\n$bad_\n" > "$M/star/settings.conf"; sh "$P/om_starkey.sh" test-short >/dev/null 2>&1
  [ ! -s "$W/send.calls" ] && tail -n 1 "$M/log/starkey.log" | grep -q 'start with the wheel star key (2) - refused' && ok "star swrc: bytes starting with the wheel star key ($(echo "$bad_" | tr '\n' ' ')) refused, nothing sent" || bad "swrc self-trigger not refused: $(cat "$W/send.calls" 2>/dev/null)"
done
rm -f "$W/send.calls"; printf 'cp_method=home\n' > "$M/star/settings.conf"; rm -f "$R/star.n"; sh "$P/om_starkey.sh" test-long >/dev/null 2>&1
[ ! -s "$W/send.calls" ] && [ "$(cut -d' ' -f1,3 "$R/star.n")" = "1 carplay" ] && ok "star cp_method=home: counted for the home screen (no D-Bus call)" || bad "cp home: $(cat "$R/star.n" 2>/dev/null)"
rm -f "$M/star/settings.conf"

# ---------------------------------------------------------------- om_runfile: output capped while it runs
printf '#!/bin/sh\ni=0; while [ $i -lt 3000 ]; do printf "%%1000s\\n" x; i=$((i + 1)); done\necho done > %s/runfile.finished\necho "RESULT: big ok"\n' "$W" > /media/usbT/big.sh
export OM_PROC_MOUNTS=$W/mounts
cp "$SRC/om_runfile.sh" "$W/rf.sh"; cp "$W/rf.sh" "$P/om_runfile_real.sh"
sh "$P/om_runfile_real.sh" /media/usbT/big.sh >/dev/null 2>&1
sz=$(wc -c < "$M/log/usb-run.log"); [ "$sz" -le 1049000 ] && [ -f "$W/runfile.finished" ] && grep -q '^\[exit 0\]$' "$M/log/usb-run.log" && grep -q 'output cut at 1 MB' "$M/log/usb-run.log" \
  && ok "om_runfile: 3 MB of output capped at 1 MB while it runs, the program still runs to the end, exit code kept" || bad "runfile cap: size $sz, finished=$([ -f "$W/runfile.finished" ] && echo y), tail=$(tail -n 2 "$M/log/usb-run.log")"
# a program that leaves a daemon holding its stdout: the result arrives when the program itself exits
printf '#!/bin/sh\n( echo daemon-start; sleep 40; echo daemon-late ) &\necho "RESULT: quick ok"\nexit 3\n' > /media/usbT/daemon.sh
rm -f "$W/popup.calls"; t0=$(date +%s); sh "$P/om_runfile_real.sh" /media/usbT/daemon.sh >/dev/null 2>&1; t1=$(date +%s)
[ $((t1 - t0)) -le 6 ] && grep -q 'FAILED (exit 3)|quick ok' "$W/popup.calls" 2>/dev/null && grep -q '^\[exit 3\]$' "$M/log/usb-run.log" \
  && ok "om_runfile: a daemon that keeps stdout open does not hold the result back ($((t1 - t0)) s, exit code and RESULT line kept)" || bad "daemon: $((t1 - t0)) s, popup=$(cat "$W/popup.calls" 2>/dev/null), log=$(tail -n 3 "$M/log/usb-run.log")"
pkill -f 'sleep 40' 2>/dev/null
# no file size limit: a program that writes a 14 MB file (like iap2_bridge.sh on copying vbtd) gets it whole
printf '#!/bin/sh\ndd if=/dev/zero of=%s/big14.bin bs=1048576 count=14 2>/dev/null; echo "dd rc=$?"\necho "RESULT: copy done"\n' "$W" > /media/usbT/big14.sh
rm -f "$W/big14.bin"; sh "$P/om_runfile_real.sh" /media/usbT/big14.sh >/dev/null 2>&1
[ "$(wc -c < "$W/big14.bin" 2>/dev/null)" -eq 14680064 ] && grep -q '^dd rc=0$' "$M/log/usb-run.log" && grep -q '^\[exit 0\]$' "$M/log/usb-run.log" \
  && ok "om_runfile: a 14 MB file written by the program arrives whole (no file size limit)" || bad "14 MB: $(wc -c < "$W/big14.bin" 2>/dev/null), log=$(tail -n 3 "$M/log/usb-run.log" | tr '\n' ' ')"
rm -f "$W/big14.bin"
! grep -q 'ulimit\|XFSZ' "$SRC/om_runfile.sh" && ok "om_runfile: no ulimit / XFSZ handling left (nothing inherited by what it starts)" || bad "ulimit still in om_runfile"
# fast writers to stdout: the log keeps 1 MB, nothing big is left in /run, and the run ends
printf '#!/bin/sh\nyes | head -c 20000000\ndd if=/dev/zero bs=1048576 count=20 2>/dev/null\necho "RESULT: writers done"\n' > /media/usbT/fill.sh
t0=$(date +%s); sh "$P/om_runfile_real.sh" /media/usbT/fill.sh >/dev/null 2>&1; t1=$(date +%s)
sz=$(wc -c < "$M/log/usb-run.log"); rs=$(du -sk "$R" | cut -f1)
[ "$sz" -le 1049200 ] && [ "$sz" -ge 1048576 ] && grep -q 'output cut at 1 MB' "$M/log/usb-run.log" && grep -q '^\[exit 0\]$' "$M/log/usb-run.log" && [ "$rs" -lt 64 ] && [ ! -e "$R/runfile.fifo" ] && [ ! -e "$R/runfile.part" ] && [ $((t1 - t0)) -le 15 ] \
  && ok "om_runfile: 40 MB from yes and dd -> 1 MB in the log, ${rs} KB left in the run dir, FIFO removed" || bad "fill: log $sz, run dir ${rs} KB, $(ls "$R"), $((t1 - t0)) s"
# a daemon left behind that keeps writing: only the drainer's cat reads it, nothing grows in /run
printf '#!/bin/sh\n( sleep 4; exec yes ) &\necho "RESULT: left a writer"\n' > /media/usbT/spew.sh
sh "$P/om_runfile_real.sh" /media/usbT/spew.sh >/dev/null 2>&1; sleep 4
rs=$(du -sk "$R" | cut -f1); lz=$(wc -c < "$M/log/usb-run.log")
pidof yes >/dev/null 2>&1 && [ "$rs" -lt 64 ] && [ "$lz" -lt 4096 ] && grep -q 'left a writer' "$M/log/usb-run.log" \
  && ok "om_runfile: a daemon that keeps writing after the run: drained to /dev/null (${rs} KB in the run dir, log ${lz} bytes)" || bad "spew: yes=$(pidof yes) run dir ${rs} KB, log $lz"
pkill yes 2>/dev/null; sleep 0.3
# /rw_data must not fill (M2): over 64 MB, or more than free space minus 100 MB -> refused; the copy never outlives the run
mkdir -p "$W/dfbin"; printf '#!/bin/sh\necho "Filesystem 1024-blocks Used Available Capacity Mounted on"\necho "/dev/x 9999999 1 $(cat %s) 1%% /rw_data"\n' "$W/df.avail" > "$W/dfbin/df"; chmod +x "$W/dfbin/df"
echo 4000000 > "$W/df.avail"
dd if=/dev/zero of=/media/usbT/huge.bin bs=1 count=0 seek=68157440 2>/dev/null
rm -f "$W/popup.calls"; PATH=$W/dfbin:$PATH sh "$P/om_runfile_real.sh" /media/usbT/huge.bin >/dev/null 2>&1
grep -q '^Run from USB - huge.bin not run|too big for /rw_data: 65 MB file' "$W/popup.calls" 2>/dev/null && [ -z "$(ls "$M/run" 2>/dev/null)" ] && grep -q 'refused' "$M/log/usb-run.log" \
  && ok "om_runfile: a 65 MB file is refused (limit 64 MB) with a pop-up, nothing copied" || bad "huge: $(cat "$W/popup.calls" 2>/dev/null)"
rm -f /media/usbT/huge.bin
{ printf '#!/bin/sh\necho "RESULT: padded ok"\nexit 0\n'; head -c 2097152 /dev/zero | tr '\0' '#'; echo; } > /media/usbT/pad.sh
echo 103424 > "$W/df.avail"; rm -f "$W/popup.calls"; PATH=$W/dfbin:$PATH sh "$P/om_runfile_real.sh" /media/usbT/pad.sh >/dev/null 2>&1
grep -q 'not run|too big for /rw_data: 2 MB file, 101 MB free' "$W/popup.calls" 2>/dev/null && [ -z "$(ls "$M/run" 2>/dev/null)" ] \
  && ok "om_runfile: a 2 MB file with 101 MB free is refused (100 MB must stay free)" || bad "margin: $(cat "$W/popup.calls" 2>/dev/null)"
echo 204800 > "$W/df.avail"; rm -f "$W/popup.calls"; PATH=$W/dfbin:$PATH sh "$P/om_runfile_real.sh" /media/usbT/pad.sh >/dev/null 2>&1
grep -q 'padded ok' "$W/popup.calls" 2>/dev/null && [ -z "$(ls "$M/run" 2>/dev/null)" ] && ok "om_runfile: with room it runs, and its copy in menu/run is removed at the end" || bad "pad run: $(cat "$W/popup.calls" 2>/dev/null), run dir: $(ls "$M/run")"
printf '#!/bin/sh\nhead -c 10 "$1" > "$2"\nexit 1\n' > "$W/dfbin/cp"; chmod +x "$W/dfbin/cp"
PATH=$W/dfbin:$PATH sh "$P/om_runfile_real.sh" /media/usbT/pad.sh >/dev/null 2>&1; rm -f "$W/dfbin/cp"
grep -q 'copy to .* failed' "$M/log/usb-run.log" && [ -z "$(ls "$M/run" 2>/dev/null)" ] && ok "om_runfile: a failed copy leaves no partial file in menu/run" || bad "partial copy: $(ls -la "$M/run")"
rm -f /media/usbT/pad.sh
printf '#!/bin/sh\n( sleep 20 ) &\necho "RESULT: left one"\n' > /media/usbT/bg.sh; sh "$P/om_runfile_real.sh" /media/usbT/bg.sh >/dev/null 2>&1
[ -z "$(ls "$M/run" 2>/dev/null)" ] && ok "om_runfile: the copy is gone even while a process it started still runs" || bad "copy kept: $(ls "$M/run")"
pkill -f 'sleep 20' 2>/dev/null
# one run at a time: a second tap while one runs gets "busy"; a stale lock is taken over
printf '#!/bin/sh\nsleep 3\necho "RESULT: slow ok"\n' > /media/usbT/slow.sh
rm -f "$W/popup.calls"; sh "$P/om_runfile_real.sh" /media/usbT/slow.sh >/dev/null 2>&1 & sp=$!; sleep 1
t0=$(date +%s); sh "$P/om_runfile_real.sh" /media/usbT/ok.sh >/dev/null 2>&1; t1=$(date +%s)
grep -q '^Run from USB - busy|' "$W/popup.calls" 2>/dev/null && [ $((t1 - t0)) -le 2 ] && grep -q 'runfile: busy' "$M/log/om_svc.log" \
  && ok "om_runfile: a second run while one is running gets a busy pop-up and starts nothing" || bad "busy: popup=$(cat "$W/popup.calls" 2>/dev/null) $((t1 - t0)) s"
wait $sp; grep -q 'slow ok' "$W/popup.calls" && ! grep -q 'ok.sh' "$M/log/usb-run.log" && [ ! -d "$R/runfile.lock" ] && ok "om_runfile: the first run's result is untouched, the lock is released" || bad "first run: $(cat "$W/popup.calls"), lock=$(ls -d "$R/runfile.lock" 2>/dev/null)"
sh -c 'exit 0' & dp=$!; wait $dp; mkdir -p "$R/runfile.lock"; echo "$dp" > "$R/runfile.lock/pid"
rm -f "$W/popup.calls"; sh "$P/om_runfile_real.sh" /media/usbT/slow.sh >/dev/null 2>&1
grep -q 'slow ok' "$W/popup.calls" && ! grep -q busy "$W/popup.calls" && [ ! -d "$R/runfile.lock" ] && ok "om_runfile: a stale lock (its pid gone) is taken over" || bad "stale lock: $(cat "$W/popup.calls")"
unset OM_PROC_MOUNTS

# ---------------------------------------------------------------- om_canlog: /rw_data space (L8)
printf '#!/bin/sh\necho "$(cat %s) %s"\n' "$W/du.kb" "$M/can" > "$W/dfbin/du"; printf '#!/bin/sh\nexit 0\n' > "$W/dfbin/dlt-convert"; chmod +x "$W/dfbin"/*
export OM_DLTDIR=$W/dlt OM_CANLOG_EVERY=1; mkdir -p "$OM_DLTDIR"; : > "$OM_DLTDIR/a.dlt"
echo 160000 > "$W/du.kb"; echo 4000000 > "$W/df.avail"
o=$(PATH=$W/dfbin:$PATH sh "$P/om_canlog.sh" on); case "$o" in *"not started: menu/can holds 156 MB"*) [ "$(sh "$P/om_canlog.sh" state)" = off ] && ok "om_canlog on: menu/can over 150 MB -> refused" || bad "canlog started anyway" ;; *) bad "can dir limit: $o" ;; esac
echo 1000 > "$W/du.kb"; echo 150000 > "$W/df.avail"
o=$(PATH=$W/dfbin:$PATH sh "$P/om_canlog.sh" on); case "$o" in *"not started: only 146 MB free"*) ok "om_canlog on: under 200 MB free on /rw_data -> refused" ;; *) bad "free limit: $o" ;; esac
echo 400000 > "$W/df.avail"
o=$(PATH=$W/dfbin:$PATH sh "$P/om_canlog.sh" on); sleep 1.5
case "$o" in *"CAN logging ON"*) [ "$(sh "$P/om_canlog.sh" state)" = on ] && ok "om_canlog on: with room it starts" || bad "canlog not running: $o" ;; *) bad "canlog on: $o" ;; esac
echo 150000 > "$W/df.avail"; i=0; while [ $i -lt 40 ] && [ "$(sh "$P/om_canlog.sh" state)" = on ]; do sleep 0.1; i=$((i + 1)); done
[ "$(sh "$P/om_canlog.sh" state)" = off ] && grep -q 'canlog: only 146 MB free on /rw_data - logging stopped' "$M/log/om_svc.log" && grep -q 'under 200 MB free' "$(cat "$R/canlog.cur")" \
  && ok "om_canlog keeper: free space under 200 MB -> the session stops itself, logged" || bad "keeper did not stop: $(sh "$P/om_canlog.sh" state)"
sh "$P/om_canlog.sh" off >/dev/null 2>&1; rm -f "$M/can"/*.txt; unset OM_DLTDIR OM_CANLOG_EVERY

# ---------------------------------------------------------------- om_ssh: never drops another AP's address
SB=$W/sshbin; mkdir -p "$SB"
for c in ip iptables connmanctl rfkill; do printf '#!/bin/sh\necho "%s $*" >> %s/net.calls\n' "$c" "$W" > "$SB/$c"; done
cat >> "$SB/ip" <<EOF
case "\$*" in "-4 -o addr show dev wlan0") [ -f "$W/iw.ap" ] && echo "3: wlan0    inet 10.0.0.1/24 brd 10.0.0.255 scope global wlan0" ;; esac
EOF
printf '#!/bin/sh\nexit 1\n' >> "$SB/iptables"   # -C: rule absent
cat > "$SB/iw" <<EOF
#!/bin/sh
[ -f "$W/iw.ap" ] && printf '\ttype AP\n\tssid CarPlay-Test\n'
exit 0
EOF
cat > "$SB/pidof" <<EOF
#!/bin/sh
[ "\$1" = wpa_supplicant ] && cat "$W/wpa.pids" 2>/dev/null
exit 0
EOF
chmod +x "$SB"/*
printf '#!/bin/sh\nwhile :; do sleep 1; done\n' > "$W/wpa_supplicant"; chmod +x "$W/wpa_supplicant"
OPATH=$PATH; export PATH=$SB:$PATH
mkdir -p "$M/ssh"
# a note left from an earlier boot that says "own AP", no AP of ours running
echo "Old-AP|192.168.44.1|own" > "$R/ssh.net"; : > "$R/ssh.want"; rm -f "$W/net.calls" "$W/wpa.pids"
sh "$P/om_ssh.sh" stop >/dev/null 2>&1
! grep -q '^ip ' "$W/net.calls" 2>/dev/null && ok "om_ssh stop with a stale 'own' note and no AP of ours: wlan0 untouched (no ip call)" || bad "om_ssh touched wlan0: $(grep '^ip ' "$W/net.calls")"
grep -q 'addr flush' "$SRC/om_ssh.sh" && bad "om_ssh still has an address flush" || ok "om_ssh never flushes wlan0"
grep -q 'NETF=\$RUN/ssh.net' "$SRC/om_ssh.sh" && ok "om_ssh keeps its network note in /run (gone after a reboot)" || bad "NETF not in /run"
# our own AP running: only our address goes, connman Wi-Fi switched back on
"$W/wpa_supplicant" -B -i wlan0 -c "$R/ssh-ap.conf" & wp=$!; sleep 0.3; echo "$wp" > "$W/wpa.pids"
: > "$M/ssh/.connman-wifi-off"; : > "$R/ssh.want"; rm -f "$W/net.calls"
sh "$P/om_ssh.sh" stop >/dev/null 2>&1; sleep 0.3
grep -qx 'ip addr del 192.168.44.1/24 dev wlan0' "$W/net.calls" && ! kill -0 "$wp" 2>/dev/null && ok "om_ssh stop with our AP: our wpa_supplicant stopped, only 192.168.44.1/24 removed" || bad "own AP stop: $(cat "$W/net.calls")"
grep -qx 'connmanctl enable wifi' "$W/net.calls" && [ ! -f "$M/ssh/.connman-wifi-off" ] && ok "om_ssh stop: connman Wi-Fi switched back on (not left off across reboots)" || bad "connman not restored"
# bootfix: the note goes only when connmanctl succeeds
cp "$SB/connmanctl" "$W/connmanctl.ok"; printf '#!/bin/sh\necho "connmanctl $*" >> %s/net.calls\nexit 1\n' "$W" > "$SB/connmanctl"; chmod +x "$SB/connmanctl"
: > "$M/ssh/.connman-wifi-off"; sh "$P/om_ssh.sh" bootfix >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && [ -f "$M/ssh/.connman-wifi-off" ] && ok "om_ssh bootfix: connmanctl failing -> note kept for a retry, rc 1" || bad "bootfix failure: rc $rc"
cp "$W/connmanctl.ok" "$SB/connmanctl"; sh "$P/om_ssh.sh" bootfix >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ ! -f "$M/ssh/.connman-wifi-off" ] && ok "om_ssh bootfix: connmanctl ok -> note removed, rc 0" || bad "bootfix success: rc $rc"
sh "$P/om_ssh.sh" bootfix >/dev/null 2>&1 && ok "om_ssh bootfix without a note: nothing to do, rc 0" || bad "bootfix no note"
# "enable wifi" failing because Wi-Fi is already on: connmanctl technologies decides
for pw in True False; do
  printf '#!/bin/sh\ncase "$1" in\n technologies) printf "/net/connman/technology/ethernet\\n  Name = Wired\\n  Powered = True\\n/net/connman/technology/wifi\\n  Name = WiFi\\n  Type = wifi\\n  Powered = %s\\n  Connected = False\\n/net/connman/technology/bluetooth\\n  Powered = True\\n" ;;\n *) echo "Error wifi: Already enabled" >&2; exit 1 ;;\nesac\n' "$pw" > "$SB/connmanctl"; chmod +x "$SB/connmanctl"
  : > "$M/ssh/.connman-wifi-off"; sh "$P/om_ssh.sh" bootfix >/dev/null 2>&1; rc=$?
  if [ $pw = True ]; then
    [ "$rc" -eq 0 ] && [ ! -f "$M/ssh/.connman-wifi-off" ] && ok "om_ssh bootfix: enable fails but wifi Powered = True -> note removed, rc 0" || bad "bootfix powered True: rc $rc"
  else
    [ "$rc" -ne 0 ] && [ -f "$M/ssh/.connman-wifi-off" ] && ok "om_ssh bootfix: enable fails and wifi Powered = False (other technologies True) -> note kept, rc 1" || bad "bootfix powered False: rc $rc"
  fi
done
cp "$W/connmanctl.ok" "$SB/connmanctl"; rm -f "$M/ssh/.connman-wifi-off"
rm -f "$W/wpa.pids"
# someone else's wpa_supplicant is never ours
"$W/wpa_supplicant" -c /run/iap2bt/wpa_ap.conf & op=$!; sleep 0.3; echo "$op" > "$W/wpa.pids"; rm -f "$W/net.calls"; : > "$R/ssh.want"
sh "$P/om_ssh.sh" stop >/dev/null 2>&1
kill -0 "$op" 2>/dev/null && ! grep -q '^ip ' "$W/net.calls" && ok "om_ssh stop leaves the CarPlay AP's wpa_supplicant and address alone" || bad "killed or touched the CarPlay AP"
kill "$op" 2>/dev/null; rm -f "$W/wpa.pids"
# port range and the listen address
printf 'port=22\n' > "$M/ssh/ap.conf"; rm -f "$W/net.calls"; : > "$R/ssh.want"; sh "$P/om_ssh.sh" stop >/dev/null 2>&1
grep -q 'iptables -D INPUT -i wlan0 -p tcp --dport 2222' "$W/net.calls" && ok "om_ssh: port=22 (below 1024) -> 2222" || bad "port range: $(grep iptables "$W/net.calls")"
printf 'port=70000\n' > "$M/ssh/ap.conf"; rm -f "$W/net.calls"; sh "$P/om_ssh.sh" stop >/dev/null 2>&1
grep -q -- '--dport 2222' "$W/net.calls" && ok "om_ssh: port=70000 -> 2222" || bad "port 70000"
printf 'port=2200\n' > "$M/ssh/ap.conf"; rm -f "$W/net.calls"; sh "$P/om_ssh.sh" stop >/dev/null 2>&1
grep -q -- '--dport 2200' "$W/net.calls" && ok "om_ssh: port=2200 kept" || bad "port 2200"
rm -f "$M/ssh/ap.conf"
printf '#!/bin/sh\n[ "$1" = dropbearkey ] && { : > "$5"; exit 0; }\necho "$*" > %s/dropbear.args\nwhile :; do sleep 1; done\n' "$W" > "$M/ssh/dropbearmulti"; chmod +x "$M/ssh/dropbearmulti"
echo "ssh-ed25519 AAAATEST desk" > "$M/ssh/authorized_keys"
: > "$W/iw.ap"; "$W/wpa_supplicant" -c /run/iap2bt/wpa_ap.conf & op=$!; sleep 0.3; echo "$op" > "$W/wpa.pids"
sh "$P/om_ssh.sh" start >/dev/null 2>&1; sleep 1.5
grep -q -- '-p 10.0.0.1:2222' "$W/dropbear.args" 2>/dev/null && ok "om_ssh: dropbear listens on the AP address only (-p 10.0.0.1:2222)" || bad "dropbear args: $(cat "$W/dropbear.args" 2>/dev/null)"
sh "$P/om_ssh.sh" stop >/dev/null 2>&1; kill "$op" 2>/dev/null; rm -f "$W/iw.ap" "$W/wpa.pids"
# the key (L5): in dropbear's namespace a home of our own; without one the real ~/.ssh, removed at stop
export OM_PASSWD=$W/passwd; mkdir -p "$W/rh"; echo "root:x:0:0:root:$W/rh:/bin/sh" > "$OM_PASSWD"
printf '#!/bin/sh\nexit 1\n' > "$W/unshare-no"; chmod +x "$W/unshare-no"; export OM_UNSHARE=$W/unshare-no
: > "$W/iw.ap"; "$W/wpa_supplicant" -c /run/iap2bt/wpa_ap.conf & op=$!; sleep 0.3; echo "$op" > "$W/wpa.pids"
echo "root:x:0:0:root:/home/root:/usr/sbin/nologin" > /tmp/passwd; echo /bin/sh > /tmp/shells
sh "$P/om_ssh.sh" start >/dev/null 2>&1; sleep 1.5
[ -f "$R/passwd.orig" ] && [ ! -e "$M/ssh/.passwd.orig" ] && grep -q nologin "$R/passwd.orig" && grep -q 'root:.*:/bin/sh$' /tmp/passwd && ok "om_ssh, no namespace: the /tmp/passwd backup is kept in /run (not in menu/ssh)" || bad "passwd backup: $(ls "$R" "$M/ssh")"
cmp -s "$W/rh/.ssh/authorized_keys" "$M/ssh/authorized_keys" && ok "om_ssh, no mount namespace: the key goes into root's real ~/.ssh" || bad "global key: $(ls -la "$W/rh/.ssh" 2>&1)"
grep -q "^root:x:0:0:root:$W/rh:/bin/sh" "$M/ssh/passwd.global" && ok "om_ssh: the no-namespace passwd copy keeps root's real home" || bad "passwd.global: $(cat "$M/ssh/passwd.global")"
echo "root:x:0:0:root:/stale:/bin/stale" > "$M/ssh/.passwd.orig"
sh "$P/om_ssh.sh" stop >/dev/null 2>&1
[ ! -e "$W/rh/.ssh/authorized_keys" ] && ok "om_ssh stop: root's authorized_keys (identical to ours) removed" || bad "key left after stop"
grep -q nologin /tmp/passwd && ! grep -q stale /tmp/passwd && [ ! -e "$R/passwd.orig" ] && ok "om_ssh stop: /tmp/passwd restored from the /run backup; an old menu/ssh backup is never used" || bad "restore: $(cat /tmp/passwd)"
rm -f "$M/ssh/.passwd.orig"
echo "ssh-ed25519 AAAAOWNER own" > "$W/rh/.ssh/authorized_keys"
sh "$P/om_ssh.sh" start >/dev/null 2>&1; sleep 1.5
grep -q OWNER "$W/rh/.ssh/authorized_keys" && grep -q 'exists and differs from ours' "$M/log/dropbear.log" && ok "om_ssh, no namespace: an existing different authorized_keys is not overwritten (logged)" || bad "owner key overwritten: $(cat "$W/rh/.ssh/authorized_keys")"
sh "$P/om_ssh.sh" stop >/dev/null 2>&1
grep -q OWNER "$W/rh/.ssh/authorized_keys" && ok "om_ssh stop: a different authorized_keys is left alone" || bad "owner key removed at stop"
rm -f "$W/rh/.ssh/authorized_keys"
printf '#!/bin/sh\n[ "$1" = -m ] && shift\nexec "$@"\n' > "$W/unshare-yes"; chmod +x "$W/unshare-yes"; export OM_UNSHARE=$W/unshare-yes
sh "$P/om_ssh.sh" start >/dev/null 2>&1; sleep 1.5
cmp -s "$M/ssh/home/.ssh/authorized_keys" "$M/ssh/authorized_keys" && [ "$(stat -c %a "$M/ssh/home/.ssh")" = 700 ] && [ "$(stat -c %a "$M/ssh/home/.ssh/authorized_keys")" = 600 ] \
  && grep -q "^root:x:0:0:root:$M/ssh/home:/bin/sh" "$M/ssh/passwd" && ok "om_ssh, mount namespace: the key sits in menu/ssh/home, which only dropbear's passwd copy names as root's home" || bad "ns key: $(cat "$M/ssh/passwd")"
# stop-dropbear (late om-menu-off stick at boot): dropbear only, connman Wi-Fi note and AP left alone
: > "$M/ssh/.connman-wifi-off"; rm -f "$W/net.calls"
sh "$P/om_ssh.sh" stop-dropbear >/dev/null 2>&1; sleep 0.3
! pgrep -f "$M/ssh/dropbearmulti dropbear" >/dev/null && [ -f "$M/ssh/.connman-wifi-off" ] && ! grep -q connmanctl "$W/net.calls" 2>/dev/null && [ ! -f "$R/ssh.want" ] && kill -0 "$op" 2>/dev/null \
  && ok "om_ssh stop-dropbear: dropbear stopped, Wi-Fi untouched (no connmanctl, note kept, CarPlay AP alive)" || bad "stop-dropbear: $(cat "$W/net.calls" 2>/dev/null)"
rm -f "$M/ssh/.connman-wifi-off"; sh "$P/om_ssh.sh" stop >/dev/null 2>&1; kill "$op" 2>/dev/null; rm -f "$W/iw.ap" "$W/wpa.pids"; unset OM_UNSHARE OM_PASSWD
# start_ap never while CarPlay brings its Wi-Fi up (M1): bootrun, AP keeper, iap2bt, or the menu's CarPlay lock
printf 'ssid=DeskSSH\npsk=desk-test-pass\n' > "$M/ssh/ap.conf"
export OM_IAP2_RUN=$W/iap2r; mkdir -p "$OM_IAP2_RUN" "$W/fk"
printf '#!/bin/sh\nwhile :; do sleep 1; done\n' > "$W/fk/iap2_bridge.sh"; cp "$W/fk/iap2_bridge.sh" "$W/fk/iap2bt"; cp "$W/fk/iap2_bridge.sh" "$W/fk/om_carplay.sh"; chmod +x "$W/fk"/*
for c in "bootrun.pid|$W/fk/iap2_bridge.sh bootrun" "apkeeper.pid|$W/fk/iap2_bridge.sh apkeeper" "pid|$W/fk/iap2bt run $W/x.conf"; do
  pf=${c%%|*}; set -- ${c#*|}; "$@" & cp_=$!; sleep 0.2; echo "$cp_" > "$OM_IAP2_RUN/$pf"
  "$W/wpa_supplicant" -c /run/iap2bt/wpa_ap.conf & op=$!; sleep 0.2; echo "$op" > "$W/wpa.pids"; rm -f "$W/popup.calls" "$W/net.calls"
  sh "$P/om_ssh.sh" start >/dev/null 2>&1; sleep 0.5
  kill -0 "$op" 2>/dev/null && ! grep -q 'connmanctl disable' "$W/net.calls" 2>/dev/null && grep -q "CarPlay is bringing up its Wi-Fi ($pf)" "$M/log/om_ssh.log" && [ "$(grep -c . "$W/popup.calls")" = 1 ] && grep -q '^SSH not started|CarPlay is bringing up its Wi-Fi - tap SSH again once wireless CarPlay is up|' "$W/popup.calls" && grep -q 'RESULT: SSH not started - CarPlay is bringing up its Wi-Fi - tap SSH again' "$M/log/om_ssh.log" \
    && ok "om_ssh start_ap: CarPlay's $pf process alive -> no own AP, CarPlay's wpa_supplicant left running, one pop-up: tap SSH again once CarPlay is up" || bad "start_ap during $pf: $(tail -n 2 "$M/log/om_ssh.log")"
  [ ! -f "$R/ssh.want" ] && [ "$(sh "$P/om_ssh.sh" state)" = off ] && ok "om_ssh start refused for $pf: not left 'wanted' (switch shows off, the next tap starts SSH)" || bad "ssh.want left after $pf refusal"
  sh "$P/om_ssh.sh" stop >/dev/null 2>&1; kill "$cp_" "$op" 2>/dev/null; rm -f "$OM_IAP2_RUN/$pf" "$W/wpa.pids"
done
echo 99999 > "$OM_IAP2_RUN/pid"; sleep 30 & xp=$!; echo "$xp" > "$OM_IAP2_RUN/bootrun.pid"
"$W/fk/om_carplay.sh" on & lp=$!; sleep 0.2; mkdir -p "$R/carplay.busy"; echo "$lp" > "$R/carplay.busy/pid"; rm -f "$W/net.calls" "$W/popup.calls"
sh "$P/om_ssh.sh" start >/dev/null 2>&1; sleep 0.3
grep -q 'CarPlay is bringing up its Wi-Fi (carplay.busy)' "$M/log/om_ssh.log" && ! grep -q 'connmanctl disable' "$W/net.calls" 2>/dev/null && grep -q 'SSH starts with wireless CarPlay' "$W/popup.calls" && ! grep -q 'tap SSH again' "$W/popup.calls" \
  && ok "om_ssh start_ap: the menu's CarPlay Start/Stop holds its lock -> no own AP (stale iap2bt/bootrun pid files ignored)" || bad "carplay.busy not respected: $(tail -n 2 "$M/log/om_ssh.log")"
[ -f "$R/ssh.want" ] && [ "$(sh "$P/om_ssh.sh" state)" = on ] && ok "om_ssh start during the CarPlay lock: stays 'wanted' (reclaim at the end of Start/Stop starts it)" || bad "ssh.want dropped in the follow case"
rm -f "$W/popup.calls"; sh "$P/om_ssh.sh" reclaim >/dev/null 2>&1; sleep 0.5
grep -q '^SSH not started|CarPlay Start/Stop is running - SSH starts with wireless CarPlay|' "$W/popup.calls" && ok "om_ssh reclaim refused by the CarPlay lock: its own pop-up says SSH follows CarPlay" || bad "reclaim pop-up: $(cat "$W/popup.calls" 2>/dev/null)"
rm -f "$W/net.calls"; OM_CP_HOLDER=1 sh "$P/om_ssh.sh" reclaim >/dev/null 2>&1
grep -q 'connmanctl disable wifi' "$W/net.calls" && grep -q 'own AP up' "$M/log/om_ssh.log" && ok "om_ssh reclaim inside the CarPlay sequence (OM_CP_HOLDER=1): not refused by its own lock" || bad "holder refused: $(tail -n 2 "$M/log/om_ssh.log")"
sh "$P/om_ssh.sh" stop >/dev/null 2>&1; kill "$lp" "$xp" 2>/dev/null; rm -rf "$R/carplay.busy" "$OM_IAP2_RUN" "$M/ssh/ap.conf"; unset OM_IAP2_RUN
export PATH=$OPATH

echo; [ "$fail" -eq 0 ] && echo "ALL PASS" || echo "SOME TESTS FAILED"
exit "$fail"
