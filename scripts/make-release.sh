#!/usr/bin/env bash
# make-release.sh - assemble the USB-stick release (install.sh + usb/ + docs).
# usage: make-release.sh [--out DIR] [--no-archive] [--with-psk] [--allow-stale]
#   By default the hotspot passphrase baked into the bundle (AP.txt) is NOT shipped: the release
#   copy of iap2_bridge.sh carries an empty PSK and the template's owner placeholder, and the
#   unit takes the real one from iap2_ap.txt (psk=...) on the stick or from the running owner AP.
#   --with-psk ships the bundle's passphrase as is; the output is then named ...-PRIVATE.
#   --allow-stale skips the "bundle older than its sources" refusal (e.g. after a fresh checkout).
set -euo pipefail
D=$(cd "$(dirname "$0")/.." && pwd -P)
OUT=""; ARCHIVE=1; WITH_PSK=0; ALLOW_STALE=0
usage(){ echo "usage: $0 [--out DIR] [--no-archive] [--with-psk] [--allow-stale]"; exit 2; }
while [ $# -gt 0 ]; do
	case "$1" in
		--out) OUT=${2:?}; shift 2 ;;
		--no-archive) ARCHIVE=0; shift ;;
		--with-psk) WITH_PSK=1; shift ;;
		--allow-stale) ALLOW_STALE=1; shift ;;
		*) usage ;;
	esac
done
V=$(cd "$D" && git describe --tags --always --dirty 2>/dev/null || date +%Y-%m-%d)
[ -n "$OUT" ] || OUT="$D/dist/addioCable-HyundaiCarplay-$V"
while [ "${#OUT}" -gt 1 ] && [ "${OUT%/}" != "$OUT" ]; do OUT=${OUT%/}; done   # foo/ -> foo
if [ "$WITH_PSK" = 1 ]; then
	case "$OUT" in *-PRIVATE) ;; *) OUT="$OUT-PRIVATE" ;; esac
	echo "WARNING: --with-psk: the archive contains this build's hotspot passphrase - do not publish $OUT"
fi
B="$D/build/iap2-bridge/bundle"
SVC="$D/build/iap2-bridge/out/om-iap2-boot.service"
for f in iap2bt iap2_bridge.sh; do
	[ -s "$B/$f" ] || { echo "missing $B/$f - build the bundle first (docs/REPRODUCE.md)" >&2; exit 1; }
done
[ -s "$SVC" ] || { echo "missing $SVC"; exit 1; }

# the shared objects must be the ones the script verifies on the unit (CPAAC_SHA / HUDSHIM_SHA)
for pair in libcpaac.so:CPAAC_SHA libhudshim.so:HUDSHIM_SHA; do
	so=${pair%%:*}; var=${pair#*:}
	want=$(sed -n "s/^$var=//p" "$B/iap2_bridge.sh" | head -1 | tr -d "\"'")
	if [ -s "$B/$so" ]; then
		got=$(shasum -a 256 "$B/$so" | cut -d' ' -f1)
		[ "$got" = "$want" ] || { echo "bundle/$so ($got) is not the build iap2_bridge.sh expects ($var=${want:-empty}) - rebuild with make_bundle.sh"; exit 1; }
	elif [ -n "$want" ]; then
		echo "iap2_bridge.sh expects $so ($var=$want) but the bundle has none - rebuild with make_bundle.sh"; exit 1
	fi
done

# a bundle without a shim the unit's files call for is incomplete (upstream 864426b)
if [ ! -s "$B/libcpaac.so" ] && [ "${ALLOW_VIDEO_ONLY:-0}" != 1 ] && [ -s "$D/build/iap2-bridge/unit/libCarPlayAppFramework.so" ]; then
	echo "libcpaac.so is missing from the bundle (set ALLOW_VIDEO_ONLY=1 if intentional)" >&2; exit 1
fi
if [ ! -s "$B/libhudshim.so" ] && [ -s "$D/build/iap2-bridge/unitlibs/libc.so.6" ] && [ -s "$D/build/iap2-bridge/unitlibs/libdl.so.2" ]; then
	echo "libhudshim.so is missing from the bundle (unitlibs are present) - rebuild with make_bundle.sh" >&2; exit 1
fi

# A bundle older than its sources would ship yesterday's script or binaries under today's docs.
SHARE="$D/third_party/ioniq5-mods/iap2-bridge"
stale=""
newer(){ # newer <built file> <source>... -> the sources newer than the built file
	t=$1; shift
	for s in "$@"; do [ -e "$s" ] && [ "$s" -nt "$t" ] && echo "$s"; done; return 0
}
BD="$D/build/iap2-bridge"
stale="$stale
$(newer "$B/iap2_bridge.sh" "$D/templates/iap2_bridge.sh.in" "$BD/cave.s" "$BD/mkpatch_mac.py" "$BD/gen_iap2_bridge.py" "$BD/make_bundle.sh" "$BD"/vbtd_patch*.inc "$BD"/out/vbtd_patch*.inc "$BD/out/cpaac.inc" "$BD/out/hudshim.inc")"
stale="$stale
$(newer "$B/iap2bt" "$SHARE"/src/*.rs "$SHARE/Cargo.lock" "$SHARE/Cargo.toml")"
[ -s "$B/libcpaac.so" ] && stale="$stale
$(newer "$B/libcpaac.so" "$D/vendor/cpaac.c" "$D/vendor/aawireless.c" "$D/vendor/aawireless.h" "$BD/build_cpaac_zig.sh" "$D/scripts/build-socketonly-shim.sh")"
[ -s "$B/libhudshim.so" ] && stale="$stale
$(newer "$B/libhudshim.so" "$SHARE/hudshim/hudshim.c" "$BD/build_hudshim_zig.sh")"
if [ -n "$(printf '%s' "$stale" | tr -d '\n')" ]; then
	echo "the bundle is older than these sources (rebuild with build/iap2-bridge/make_bundle.sh):"
	printf '%s\n' "$stale" | sed '/^$/d; s/^/  /'
	if [ "$ALLOW_STALE" = 1 ]; then echo "warn: --allow-stale given - continuing with the old bundle"; else exit 1; fi
fi

# start from an empty output dir: files from an earlier release must not leak into SHA256SUMS.
# OUT is canonicalised (symlinks resolved) and may only be cleared when it is not /, $HOME, the
# repo or an ancestor of either, and - if it already has content - when it is an earlier release
# (marker written below, or install.sh + usb/SHA256SUMS).
MARK=.addiocable-release
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
OUT=${OUT%/}
[ -n "$OUT" ] || { echo "refusing --out /"; exit 1; }
mkdir -p "$(dirname "$OUT")"
if [ -d "$OUT" ]; then OUT=$(cd "$OUT" && pwd -P)   # resolves symlinks, . and ..
else OUT="$(cd "$(dirname "$OUT")" && pwd -P)/$(basename "$OUT")"
	case "$(basename "$OUT")" in .|..) echo "refusing --out $OUT"; exit 1 ;; esac
fi
H=$(cd "$HOME" 2>/dev/null && pwd -P || echo "$HOME")
for prot in / "$H" "$D"; do
	p=${prot%/}
	if [ "$OUT" = "${p:-/}" ]; then echo "refusing to clear --out $OUT (it is ${prot})"; exit 1; fi
	case "$p/" in "$OUT"/*) echo "refusing to clear --out $OUT (it contains $prot)"; exit 1 ;; esac
done
case "$OUT" in "$D"/dist/*) ;; "$D"/*) echo "refusing --out $OUT inside the repo (use $D/dist/...)"; exit 1 ;; esac
if [ -d "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then
	if [ -f "$OUT/$MARK" ] || { [ -f "$OUT/install.sh" ] && [ -f "$OUT/usb/SHA256SUMS" ]; }; then
		rm -rf "$OUT"
	else
		echo "refusing to clear --out $OUT: not empty and not an earlier release (no $MARK)"; exit 1
	fi
elif [ -e "$OUT" ] && [ ! -d "$OUT" ]; then
	echo "refusing --out $OUT: exists and is not a directory"; exit 1
fi
mkdir -p "$OUT/usb/iap2" "$OUT/usb/scripts" "$OUT/docs"
echo "addioCable release $V - this directory is cleared and rebuilt by scripts/make-release.sh" > "$OUT/$MARK"
install -m 755 "$D/usb-control/payload.sh" "$OUT/usb/payload.sh"
install -m 755 "$B/iap2bt" "$OUT/usb/iap2/iap2bt"
if [ "$WITH_PSK" = 1 ]; then chmod 700 "$OUT"; fi
install -m 755 "$B/iap2_bridge.sh" "$OUT/usb/iap2/iap2_bridge.sh"
if [ "$WITH_PSK" = 0 ]; then
	# drop the build's passphrase from the release copy (never printed); then make sure no file in
	# the release still holds it
	python3 -I - "$OUT/usb/iap2/iap2_bridge.sh" <<'PYEOF'
import re, sys
path = sys.argv[1]
s = open(path, encoding="utf-8").read()
m = re.search(r"^SSID=([^;\n]*); PSK=(.*)$", s, re.M)
if not m:
    sys.exit("release: cannot find the SSID=...; PSK=... line in iap2_bridge.sh")
psk = m.group(2)
s = s[:m.start()] + f"SSID={m.group(1)}; PSK=" + s[m.end():]
if psk:
    n = s.count(f"AP_PSK={psk}")
    if n != 1:
        sys.exit(f"release: expected one AP_PSK=<build passphrase> default, found {n}")
    s = s.replace(f"AP_PSK={psk}", "AP_PSK=ChangeMe-OwnerPSK")
    if psk in s:
        sys.exit("release: the build passphrase still occurs in iap2_bridge.sh - refusing")
with open(path, "w", encoding="utf-8") as f:
    f.write(s)
print(f"release: hotspot passphrase removed from iap2_bridge.sh ({len(psk)} chars); "
      "the unit reads psk= from iap2_ap.txt on the stick")
PYEOF
fi
if [ -s "$B/libcpaac.so" ]; then install -m 755 "$B/libcpaac.so" "$OUT/usb/iap2/libcpaac.so"; else echo "warn: no libcpaac.so (video-only bundle)"; fi
if [ -s "$B/libhudshim.so" ]; then install -m 755 "$B/libhudshim.so" "$OUT/usb/iap2/libhudshim.so"; fi
install -m 644 "$SVC" "$OUT/usb/iap2/om-iap2-boot.service"
HSVC="$D/build/iap2-bridge/out/om-hudshim-early.service"
if [ -s "$HSVC" ] && [ -s "$B/libhudshim.so" ]; then install -m 644 "$HSVC" "$OUT/usb/iap2/om-hudshim-early.service"; fi
install -m 755 "$D/scripts/capture-cluster.sh" "$OUT/usb/scripts/capture-cluster.sh"
install -m 755 "$D/scripts/flight_watch.sh" "$OUT/usb/scripts/flight_watch.sh"
install -m 755 "$D/scripts/flight_collect.sh" "$OUT/usb/scripts/flight_collect.sh"
install -m 755 "$D/scripts/flight_watch.sh" "$OUT/usb/iap2/flight_watch.sh"
install -m 755 "$D/scripts/preflight.sh" "$OUT/usb/scripts/preflight.sh"
install -m 755 "$D/scripts/probe-wifi.sh" "$OUT/usb/scripts/probe-wifi.sh"
install -m 755 "$D/install.sh" "$OUT/install.sh"
install -m 755 "$D/uninstall.sh" "$OUT/uninstall.sh"
for f in docs/INSTALL.md docs/SUPPORTED.md AGENTS.md README.md LICENSE NOTICE.md; do
	if [ -s "$D/$f" ]; then install -m 644 "$D/$f" "$OUT/$f"; else echo "warn: missing $D/$f"; fi
done
if [ "$WITH_PSK" = 0 ]; then
	# no file of the release may hold the build's passphrase (read from the bundle, never printed)
	python3 -I - "$B/iap2_bridge.sh" "$OUT" <<'PYEOF'
import os, re, sys
m = re.search(r"^SSID=[^;\n]*; PSK=(.*)$", open(sys.argv[1], encoding="utf-8").read(), re.M)
psk = m.group(1).encode() if m else b""
if psk:
    for d, _, files in os.walk(sys.argv[2]):
        for n in files:
            p = os.path.join(d, n)
            with open(p, "rb") as f:
                if psk in f.read():
                    sys.exit(f"release: {p} contains the build passphrase - refusing")
PYEOF
fi
( cd "$OUT/usb" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort | xargs shasum -a 256 > SHA256SUMS )
( cd "$OUT" && find usb -type f | sort | xargs shasum -a 256 > SHA256SUMS )
echo "release: $OUT"
( cd "$OUT" && shasum -a 256 -c SHA256SUMS >/dev/null && echo "SHA256SUMS OK" )
if [ "$ARCHIVE" = 1 ]; then
	( cd "$(dirname "$OUT")" && tar -czf "$(basename "$OUT").tar.gz" "$(basename "$OUT")" )
	[ "$WITH_PSK" = 1 ] && chmod 600 "$OUT.tar.gz"
	echo "archive: $OUT.tar.gz"
fi
