#!/bin/bash
# Push the bundle and start the bridge DETACHED: bringing the AP up takes wlan0 over, so the
# current SSH link drops. Reconnect on the car's own AP afterwards.
# Files are streamed with `ssh cat >` (the unit has no sftp-server, so scp fails).
set -eu
HOST=${HOST:?usage: HOST=<ssh-user>@<unit> PORT=2222 $0}; PORT=${PORT:-2222}
B=$(cd "$(dirname "$0")" && pwd)/bundle
SSH="ssh -p $PORT -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 $HOST"
# first contact: pins the unit's host key (accept-new); a changed key stops here with the fix
_kerr=$($SSH true 2>&1 >/dev/null) || {
	printf '%s\n' "$_kerr" >&2
	case "$_kerr" in *"IDENTIFICATION HAS CHANGED"*|*"Host key verification failed"*)
		_kh=${HOST#*@}; [ "$PORT" = 22 ] || _kh="[$_kh]:$PORT"
		echo "The unit's SSH host key differs from the one in ~/.ssh/known_hosts (reflashed or a different" >&2
		echo "unit?). If that is expected, remove the old key and retry:  ssh-keygen -R '$_kh'" >&2 ;;
	esac
	exit 1
}
# The SSID the build embedded (gen_iap2_bridge.py writes `SSID=<name>; PSK=...` on one line); the
# passphrase itself is never printed - only its length and where it is kept.
SSID=$(sed -n 's/^SSID=\([^;]*\); PSK=.*/\1/p' "$B/iap2_bridge.sh" | head -1)
[ -n "$SSID" ] || { echo "cannot read the SSID from $B/iap2_bridge.sh - rebuild with make_bundle.sh"; exit 1; }
AP_TXT=$(cd "$(dirname "$0")" && pwd)/AP.txt
PSK_LEN=$(sed -n 's/^SSID=[^;]*; PSK=\(.*\)$/\1/p' "$B/iap2_bridge.sh" | head -1 | tr -d '\n' | wc -c | tr -d ' ')
$SSH 'mkdir -p /rw_data/om/iap2'
$SSH 'cat > /rw_data/om/iap2/iap2bt' < "$B/iap2bt"
$SSH 'cat > /rw_data/om/iap2/iap2_bridge.sh' < "$B/iap2_bridge.sh"
if [ -s "$B/libcpaac.so" ]; then $SSH 'cat > /rw_data/om/iap2/libcpaac.so' < "$B/libcpaac.so"; fi
$SSH 'cd /rw_data/om/iap2 && chmod 755 iap2_bridge.sh iap2bt libcpaac.so 2>/dev/null; rm -f /rw_data/om/iap2-on.out; setsid nohup sh iap2_bridge.sh on > /rw_data/om/iap2-on.out 2>&1 < /dev/null & echo started-detached'
echo
echo "The AP takes wlan0 over: this SSH link will drop. Then, on the Mac:"
echo "  1. join Wi-Fi '$SSID' (passphrase: $PSK_LEN chars, in $AP_TXT or iap2_ap.txt on the stick)"
echo "  2. ssh -p $PORT <user>@10.42.0.1"
echo "  3. logs: /rw_data/om/iap2-bridge-*.log, /rw_data/om/iap2bt.log, /rw_data/om/iap2-on.out"
echo "  4. back to stock: sh /rw_data/om/iap2/iap2_bridge.sh off   (or reboot)"
