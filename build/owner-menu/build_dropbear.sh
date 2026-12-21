#!/bin/bash
# build_dropbear.sh - build the Owner menu's SSH server (menu/ssh/dropbearmulti) from pinned,
# signature-checked official Dropbear source, as one static x86-64 binary (musl) with zig cc.
#
# Usage:
#   TARBALL=dropbear-2026.95.tar.bz2 [OUT=out] ./build_dropbear.sh
#   then: python3 -I .../build_menu.py ... --dropbear out/dropbearmulti
#
# The tarball is not fetched here. Get it and its signature from
# https://matt.ucc.asn.au/dropbear/releases/ and check it first:
#   gpgv --keyring <dearmored dropbear-key-2015.asc> dropbear-2026.95.tar.bz2.asc dropbear-2026.95.tar.bz2
# (key F7347EF2EE2E07A267628CA944931494F29C6773, "Dropbear SSH Release Signing").
# This script then refuses any tarball whose sha256 differs from the pinned one.
#
# What is built: dropbear (server) and dropbearkey only, as dropbearmulti (no client). Key logins only:
# password logins, sftp, agent / X11 / TCP and Unix-socket forwarding and zlib are compiled out.
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd)
VER=2026.95
SHA=931b8ed5e8f5493951af656bf0e52164e7cc49a073f8942fabb580472680ad36
TARBALL=${TARBALL:?set TARBALL to dropbear-$VER.tar.bz2 (see the header)}
OUT=${OUT:-$D/out}
ZIG=${ZIG:-zig}
TGT=x86_64-linux-musl
ZIG_TESTED=0.17.1   # the version the pinned output sha256 below was produced with
OUT_SHA_TESTED=393db4d8fe42c9298de87fa252f29feff92205368a060bc5b9cbbc3113ce3bce   # this script + zig 0.17.1 on macOS (arm64)

sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
[ -f "$TARBALL" ] || { echo "no such tarball: $TARBALL" >&2; exit 1; }
zv=$("$ZIG" version 2>/dev/null || echo none)
[ "$zv" = "$ZIG_TESTED" ] || echo "note: zig $zv, not the tested $ZIG_TESTED - the binary will work but its sha256 will differ" >&2
got=$(sha256 "$TARBALL")
[ "$got" = "$SHA" ] || { echo "tarball sha256 $got is not the pinned $SHA (dropbear $VER) - refusing" >&2; exit 1; }

W=$(mktemp -d "${TMPDIR:-/tmp}/dropbear-build.XXXXXX")
ok=0
trap '[ "$ok" = 1 ] && rm -rf "$W" || echo "build files kept in $W" >&2' EXIT
tar -xjf "$TARBALL" -C "$W"
S=$W/dropbear-$VER
[ -d "$S" ] || { echo "unexpected tarball layout (no dropbear-$VER/)" >&2; exit 1; }

# Build-time options (Dropbear reads localoptions.h over default_options.h).
cat > "$S/localoptions.h" <<'EOF'
/* Owner menu (Gen5W) build: key logins only, nothing forwarded. */
#define DROPBEAR_SVR_PASSWORD_AUTH 0
#define DROPBEAR_SVR_PAM_AUTH 0
#define DROPBEAR_SVR_PUBKEY_AUTH 1
#define DROPBEAR_SVR_AGENTFWD 0
#define DROPBEAR_X11FWD 0
#define DROPBEAR_SVR_LOCALTCPFWD 0
#define DROPBEAR_SVR_REMOTETCPFWD 0
#define DROPBEAR_SVR_LOCALSTREAMFWD 0
#define DROPBEAR_SVR_REMOTESTREAMFWD 0
#define DROPBEAR_CLI_LOCALTCPFWD 0
#define DROPBEAR_CLI_REMOTETCPFWD 0
#define DROPBEAR_CLI_AGENTFWD 0
#define DROPBEAR_CLI_PROXYCMD 0
#define DROPBEAR_CLI_NETCAT 0
#define DROPBEAR_ED25519 1
#define DROPBEAR_ECDSA 1
#define DROPBEAR_RSA 1
#define DROPBEAR_DSS 0
#define DROPBEAR_SVR_MULTIUSER 1
#define DO_MOTD 0
#define DROPBEAR_SFTPSERVER 0
/* the menu tracks the server by its own pid file; keep dropbear's off /var (persistent here) */
#define DROPBEAR_PIDFILE "/run/om-menu/dropbear-self.pid"
EOF

unset CPPFLAGS LIBS LDLIBS CONFIG_SITE MAKEFLAGS MFLAGS   # nothing from the caller's environment changes the build
export CC="$ZIG cc -target $TGT"
export AR="$ZIG ar" RANLIB="$ZIG ranlib"
export CFLAGS="-Os -fPIE -fno-strict-aliasing -ffunction-sections -fdata-sections"
export LDFLAGS="-static-pie -s -Wl,--gc-sections"   # static-pie: full ASLR for a root daemon
( cd "$S" && ./configure --host=$TGT --disable-zlib --disable-pam \
    --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmp --disable-wtmpx \
    --disable-loginfunc --disable-pututline --disable-pututxline >"$W/configure.log" 2>&1 ) \
  || { tail -30 "$W/configure.log" >&2; exit 1; }
( cd "$S" && make -j4 PROGRAMS="dropbear dropbearkey" MULTI=1 >"$W/make.log" 2>&1 ) \
  || { tail -30 "$W/make.log" >&2; exit 1; }

if command -v file >/dev/null 2>&1; then
  f=$(file "$S/dropbearmulti")
  case "$f" in *x86-64*) ;; *) echo "not an x86-64 binary: $f" >&2; exit 1 ;; esac
  case "$f" in *"static-pie linked"*) ;; *) echo "not a static-pie binary: $f" >&2; exit 1 ;; esac
  case "$f" in *"not stripped"*) echo "binary is not stripped" >&2; exit 1 ;; esac
else
  echo "note: no 'file' command - static/stripped/x86-64 checks skipped" >&2
fi
mkdir -p "$OUT"
cp "$S/dropbearmulti" "$OUT/dropbearmulti.new" && chmod 755 "$OUT/dropbearmulti.new" && mv -f "$OUT/dropbearmulti.new" "$OUT/dropbearmulti"
ok=1
h=$(sha256 "$OUT/dropbearmulti")
echo "built $OUT/dropbearmulti (dropbear $VER, static-pie $TGT) sha256 $h"
[ "$h" = "$OUT_SHA_TESTED" ] || echo "note: differs from the reviewed build $OUT_SHA_TESTED (expected with another zig or host)" >&2
