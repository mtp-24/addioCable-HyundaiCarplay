#!/bin/sh
# Prepare the jailbreak USB stick for a car session.
# usage: prepare-stick.sh /Volumes/IONIQ6 [markers...]
#   bundle dir: $BUNDLE or ../build/iap2-bridge/bundle (relative to this script)
# Copies: full payload.sh, iap2/{iap2_bridge.sh,iap2bt,libcpaac.so} plus the optional
# libhudshim.so / om-iap2-boot.service / om-hudshim-early.service / flight_watch.sh when built,
# scripts/{preflight,capture-cluster,flight_watch,flight_collect,probe-wifi}.sh, then writes
# SHA256SUMS (what `deploy` verifies, fail-closed) and creates the requested markers
# (e.g. deploy hud-demo collect). Optional files the bundle no longer has are removed from the
# stick so a deploy cannot install a stale copy.
# Dev stick: iap2_bridge.sh is the bundle's own (with this build's hotspot passphrase); for a
# shareable stick use scripts/make-release.sh.
set -u
V=${1:?usage: prepare-stick.sh /Volumes/IONIQ6 [markers...]}
shift
D=$(cd "$(dirname "$0")" && pwd)
B=${BUNDLE:-$D/../build/iap2-bridge/bundle}
[ -d "$V" ] || { echo "not mounted: $V"; exit 1; }
cp "$D/../usb-control/payload.sh" "$V/payload.sh" && chmod 755 "$V/payload.sh"
mkdir -p "$V/iap2"
for f in iap2_bridge.sh iap2bt libcpaac.so; do
	[ -f "$B/$f" ] || { echo "missing bundle file $B/$f - build first"; exit 1; }
	cp "$B/$f" "$V/iap2/$f" || { echo "copy of $f failed"; exit 1; }
done
OUTD="$D/../build/iap2-bridge/out"
# optional: copy when built, otherwise remove any older copy from the stick
opt(){ # opt <source> <stick path>
	if [ -s "$1" ]; then cp "$1" "$V/$2" || { echo "copy of $2 failed"; exit 1; }; else rm -f "$V/$2"; fi
}
opt "$B/libhudshim.so" iap2/libhudshim.so
opt "$OUTD/om-iap2-boot.service" iap2/om-iap2-boot.service
if [ -s "$B/libhudshim.so" ]; then opt "$OUTD/om-hudshim-early.service" iap2/om-hudshim-early.service
else rm -f "$V/iap2/om-hudshim-early.service"; fi
opt "$D/flight_watch.sh" iap2/flight_watch.sh
if [ -n "${EXTRA_CONF:-}" ] && [ -s "$EXTRA_CONF" ]; then cp "$EXTRA_CONF" "$V/iap2/extra.conf"; fi
mkdir -p "$V/scripts"
for s in preflight.sh capture-cluster.sh flight_watch.sh flight_collect.sh probe-wifi.sh; do
	cp "$D/$s" "$V/scripts/$s" && chmod 755 "$V/scripts/$s" 2>/dev/null
	[ -s "$V/scripts/$s" ] || { echo "copy of scripts/$s failed"; exit 1; }
done
# display.conf: only a real one is put on the stick. An empty file used to be written here and a
# deploy installed it, silently dropping the DPI override (seen 2026-12-03: n5/n6 gone, UI small).
# CLEAR_DISPLAY=1 is the explicit way to remove the override.
if [ -n "${DISPLAY_CONF_FILE:-}" ] && [ -s "$DISPLAY_CONF_FILE" ]; then
	cp "$DISPLAY_CONF_FILE" "$V/iap2/display.conf"
elif [ "${CLEAR_DISPLAY:-0}" = 1 ]; then
	: > "$V/iap2/display.conf"
else
	rm -f "$V/iap2/display.conf"   # the stick's own previous override stays only if it is a real file
fi
# SHA256SUMS over everything this script put on the stick (deploy checks the iap2/ lines, flight-box
# the iap2_bridge.sh line); paths relative to the stick root, as on a release stick
( cd "$V" && find payload.sh iap2 scripts -type f ! -name '.*' 2>/dev/null | sort | while IFS= read -r f; do
	shasum -a 256 "$f"
done ) > "$V/SHA256SUMS.new" && mv -f "$V/SHA256SUMS.new" "$V/SHA256SUMS" || { echo "writing SHA256SUMS failed"; exit 1; }
( cd "$V" && shasum -a 256 -c SHA256SUMS >/dev/null ) || { echo "SHA256SUMS does not verify on the stick"; exit 1; }
for m in "$@"; do : > "$V/$m"; done
sync
echo "prepared $V"
ls -l "$V/payload.sh" "$V/iap2" 2>/dev/null | head -12
[ $# -gt 0 ] && { echo "markers:"; for m in "$@"; do echo "  $m"; done; }
