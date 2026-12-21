#!/bin/sh
# Tests for the Wi-Fi secret redaction block shared by usb-control/payload.sh and
# scripts/flight_collect.sh. Runs anywhere (macOS sh, busybox sh); touches only a temp dir.
#   sh usb-control/redact_test.sh            or
#   docker run --rm -v "$PWD":/r busybox:1.36 sh /r/usb-control/redact_test.sh
set -u
H=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d 2>/dev/null || echo "/tmp/redact-test.$$"); mkdir -p "$T"
trap 'rm -rf "$T"' EXIT
fails=0
ok(){ echo "PASS  $*"; }
bad(){ echo "FAIL  $*"; fails=$((fails+1)); }
blk(){ awk '/^# ---- Wi-Fi secret redaction/{p=1} p{print} /^# ---- end of redaction block/{exit}' "$1"; }

blk "$H/usb-control/payload.sh" > "$T/a"; blk "$H/scripts/flight_collect.sh" > "$T/b"
[ -s "$T/a" ] || { bad "redaction block not found in payload.sh"; exit 1; }
cmp -s "$T/a" "$T/b" && ok "payload.sh and flight_collect.sh carry the same redaction block" || bad "redaction blocks differ"
. "$T/a"

# by key: the reviewer's samples that used to survive (value x must not appear in the output)
while IFS= read -r line; do
	[ -n "$line" ] || continue
	out=$(printf '%s\n' "$line" | redact)
	case "$out" in *x*) bad "key: [$line] -> [$out]" ;; *) ok "key: [$line] -> [$out]" ;; esac
done <<'EOF'
SSID=Car; PSK=x
  [ -n "$AP_PSK" ] || { AP_PSK=x; }
#psk="x"
+ PSK=x
12:00:01 ap: psk=x
wpa_psk=x
password="x"
Config { ssid: "Car", passphrase: "x" }
PSK = x
wpa_passphrase=x
  OWNER_PSK='x'
ap_psk=x
Wifi_Password: x
{"ssid":"Car","passphrase":"x"}
<passphrase>x</passphrase>
> SET_NETWORK 0 psk "x"
+ wpa_passphrase MyCar x
sae_password=x
EOF

# lines without secrets are left alone
for line in 'compass=12 heading=3' 'COMPASS: 270' 'key_mgmt=WPA-PSK pairwise=CCMP' 'AP credentials: passphrase 24 chars from USB' 'psk_usable(){ :; }' 'bypass=1'; do
	out=$(printf '%s\n' "$line" | redact)
	[ "$out" = "$line" ] && ok "untouched: [$line]" || bad "changed: [$line] -> [$out]"
done

# by value: a known secret is replaced as a fixed string anywhere, whatever characters it has
printf '%s\n' 'we&ird\.*[x]$%s' 'Plain-Secret-123' > "$T/sf"
out=$(printf '%s\n' 'pre we&ird\.*[x]$%s mid Plain-Secret-123 end Plain-Secret-123' | REDACT_SECRETS="$T/sf" redact)
[ "$out" = 'pre <hidden> mid <hidden> end <hidden>' ] && ok "value: fixed-string replace ($out)" || bad "value: [$out]"

# value collection: quotes stripped before comments; only a blank-preceded # starts a comment
mkdir -p "$T/stick"
printf 'ssid=Car\npsk="FAKEhash#tail02"\n' > "$T/stick/iap2_ap.txt"
got=$(usb_root="$T/stick" redact_secrets | grep -c '^FAKEhash#tail02$')
[ "$got" = 1 ] && ok "secrets: psk=\"FAKEhash#tail02\" collected whole" || bad "secrets: quoted value with # not collected"
printf 'psk=unquoted#Hash99 # a comment\n' > "$T/stick/iap2_ap.txt"
got=$(usb_root="$T/stick" redact_secrets | grep -c '^unquoted#Hash99$')
[ "$got" = 1 ] && ok "secrets: unquoted value keeps #, a ' # comment' is dropped" || bad "secrets: unquoted # value wrong"

# the Android Auto hand-off file (/run/iap2bt/aa.env): its psk= is collected. Needs a writable
# /run (the busybox container as root); elsewhere only the path is checked.
grep -q '/run/iap2bt/aa.env' "$T/a" && ok "secrets: /run/iap2bt/aa.env is read" || bad "secrets: aa.env not in redact_secrets"
if [ ! -e /run/iap2bt ] && mkdir -p /run/iap2bt 2>/dev/null; then
	printf 'ssid=Car\npsk=AAenvSecret-77\nbssid=02:00:00:00:00:01\n' > /run/iap2bt/aa.env
	got=$(usb_root="$T/stick" redact_secrets | grep -c '^AAenvSecret-77$')
	rm -rf /run/iap2bt
	[ "$got" = 1 ] && ok "secrets: aa.env psk collected" || bad "secrets: aa.env psk not collected"
else
	echo "SKIP  aa.env value check (/run/iap2bt exists or /run not writable)"
fi

# redact_tree: text rewritten, binaries skipped, clean files keep their bytes
mkdir -p "$T/tree/sub"
printf 'x psk=abc\n' > "$T/tree/sub/a.log"
printf 'psk=abc\000bin\n' > "$T/tree/b.dat"
printf 'psk=abc\n' > "$T/tree/c.pcap"
printf 'clean\n' > "$T/tree/d.txt"
printf 'boot\000\000 psk=abc\n' > "$T/tree/e.log"
redact_tree "$T/tree"
[ "$(cat "$T/tree/e.log")" = 'boot psk=<hidden>' ] && ok "redact_tree redacts a *.log with NULs (NULs stripped)" || bad "redact_tree: e.log not redacted"
[ "$(cat "$T/tree/sub/a.log")" = 'x psk=<hidden>' ] && ok "redact_tree rewrites text files" || bad "redact_tree: $(cat "$T/tree/sub/a.log")"
grep -q abc "$T/tree/b.dat" && ok "redact_tree skips a file with NUL bytes" || bad "redact_tree touched a binary"
grep -q abc "$T/tree/c.pcap" && ok "redact_tree skips *.pcap" || bad "redact_tree touched a pcap"
[ "$(cat "$T/tree/d.txt")" = clean ] && [ ! -e "$T/tree/d.txt.red" ] && ok "redact_tree leaves clean files and no .red" || bad "clean file changed"

[ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
