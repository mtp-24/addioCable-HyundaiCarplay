#!/bin/sh
# Install and enable the wireless-CarPlay boot unit on the head unit.
# usage: install-boot-unit.sh <ssh-user>@<unit> [port]
#   Prerequisite: the bridge files are already in /rw_data/om/iap2/ (see push_bundle.sh).
#   The unit's host key is pinned on first use (StrictHostKeyChecking=accept-new): a changed key
#   later stops the script instead of being accepted silently.
set -eu
H=${1:?usage: install-boot-unit.sh <ssh-user>@<unit> [port]}
P=${2:-2222}
D=$(cd "$(dirname "$0")" && pwd)
U="$D/../build/iap2-bridge/out/om-iap2-boot.service"
[ -s "$U" ] || { echo "missing $U"; exit 1; }
SSH="ssh -p $P -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 $H"
# first contact: pins the unit's host key (accept-new); a changed key stops here with the fix
_kerr=$($SSH true 2>&1 >/dev/null) || {
	printf '%s\n' "$_kerr" >&2
	case "$_kerr" in *"IDENTIFICATION HAS CHANGED"*|*"Host key verification failed"*)
		_kh=${H#*@}; [ "$P" = 22 ] || _kh="[$_kh]:$P"
		echo "The unit's SSH host key differs from the one in ~/.ssh/known_hosts (reflashed or a different" >&2
		echo "unit?). If that is expected, remove the old key and retry:  ssh-keygen -R '$_kh'" >&2 ;;
	esac
	exit 1
}

# One session: / is remounted rw for the unit file and put back to ro on exit (also when a step
# fails) - only if it was read-only to begin with. The unit file arrives on stdin.
$SSH 'set -e
was_ro=0; grep -qE "^[^ ]+ / [^ ]+ ro[, ]" /proc/mounts && was_ro=1
restore(){ [ "$was_ro" = 1 ] || return 0; sync; mount -o remount,ro / 2>/dev/null || echo "warning: could not remount / read-only (stays rw until reboot)"; }
trap restore EXIT
mount -o remount,rw / || { echo "FAILED: mount -o remount,rw /"; exit 1; }
mkdir -p /etc/systemd/system/multi-user.target.wants
cat > /etc/systemd/system/om-iap2-boot.service
ln -sf ../om-iap2-boot.service /etc/systemd/system/multi-user.target.wants/om-iap2-boot.service
mkdir -p /rw_data/om/iap2
: > /rw_data/om/iap2/autostart
echo 0 > /rw_data/om/iap2/boot.trial
systemctl daemon-reload
echo "enabled: $(systemctl is-enabled om-iap2-boot.service 2>&1)"
echo "autostart: $(ls /rw_data/om/iap2/autostart 2>/dev/null || echo MISSING)  trial: $(cat /rw_data/om/iap2/boot.trial 2>/dev/null)"' < "$U"
