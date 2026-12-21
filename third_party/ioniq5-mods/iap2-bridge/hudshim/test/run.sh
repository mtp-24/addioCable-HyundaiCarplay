#!/bin/bash
# desk test of libhudshim.so's write() interposer and frame filter (host build): a pty stands in for
# the micom UART, test/fake_mm.c (named micommanager_userspace) for micommanager.
set -eu
D=$(cd "$(dirname "$0")/.." && pwd)
W=${1:-$(mktemp -d)}; mkdir -p "$W"; rm -f "$W"/*
gcc -shared -fPIC -O2 -Wall -Wextra -fvisibility=hidden -Wl,-soname,libhudshim_host.so \
  -DSHIM_TTY="\"$W/tty\"" -DSHIM_FLAG="\"$W/flag\"" -DSHIM_LOG="\"$W/shim.log\"" \
  -o "$W/libhudshim_host.so" "$D/hudshim.c" -ldl
gcc -O2 -Wall -o "$W/micommanager_userspace" "$D/test/fake_mm.c" -L"$W" -Wl,--no-as-needed -lhudshim_host -Wl,-rpath,"$W"
readelf -dW "$W/micommanager_userspace" | grep NEEDED | head -1 | grep -q libhudshim_host || { echo "FAIL shim not first"; exit 1; }
# partial writes: a fake write() after the shim records the bytes and fails on demand
mkdir -p "$W/p"
gcc -shared -fPIC -O2 -Wall -Wextra -Wl,-soname,libfakew.so -o "$W/libfakew.so" "$D/test/fake_write.c"
gcc -O2 -Wall -Wextra -o "$W/p/micommanager_userspace" "$D/test/partial.c" -L"$W" -Wl,--no-as-needed \
  -lhudshim_host -lfakew -Wl,-rpath,"$W"
python3 -I -c 'import os,sys,tty; m,s=os.openpty(); tty.setraw(s); os.symlink(os.ttyname(s), sys.argv[1]+"/tty"); os.set_inheritable(m,True); os.set_inheritable(s,True); r=os.spawnv(os.P_WAIT, sys.argv[1]+"/p/micommanager_userspace", ["mm", sys.argv[1]+"/tty", sys.argv[1]+"/flag"]); os.unlink(sys.argv[1]+"/tty"); sys.exit(r)' "$W" \
  || { echo "FAIL partial-write cases"; exit 1; }
rm -f "$W/flag" "$W/flag.2d" "$W/shim.log"
python3 -I - "$W" <<'PY'
import os, sys, subprocess, tty, time, select
w = sys.argv[1]
m, s = os.openpty(); tty.setraw(s)
os.symlink(os.ttyname(s), w + "/tty")
p = subprocess.Popen([w + "/micommanager_userspace", w + "/tty", w + "/flag"])
got = b""
while True:
    r, _, _ = select.select([m], [], [], 1.0)
    if r:
        got += os.read(m, 4096)
    elif p.poll() is not None:
        break
def fr(op, id, d):
    b = bytes([0xAA, 4, op, 0x0B if op == 0 else 2 + 1 + len(d) + 1, id >> 8, id & 255, 8 if op == 0 else len(d)]) + d + (b"\0" if op == 3 else b"")
    x = 0
    for c in b: x ^= c
    return b + bytes([x])
nav1 = fr(0, 0x4CC, bytes([8, 0, 0, 0x1e, 0, 0, 0, 0])); oth = fr(0, 0x4D8, bytes.fromhex("ff13ffff7fffffff"))
nav2 = fr(0, 0x4E8, bytes.fromhex("ffffff1effff6000")); txt = fr(3, 0x6E7, b"\xF0\0\0")
free = nav1 + oth + nav2 + oth + txt + b"hello"
own = oth + oth + b"hello"
# burst2 (fake_mm.c): each frame alone, then all of them in one write
d = bytes(range(1, 9))
b2 = [(0, 0x115), (0, 0x507), (0, 0x3CA), (0, 0x4CC), (0, 0x640), (0, 0x4D8), (3, 0x49B), (3, 0x6E7)]
G3 = {0x4CC, 0x640, 0x6E7}
D2 = {0x115, 0x507, 0x3CA, 0x49B}
def burst2(left_out):
    fs = [fr(op, i, b"\xF0\0\0" if op == 3 else d) for op, i in b2 if i not in left_out]
    return b"".join(fs) + b"".join(fs)
want = free + burst2(set()) + own + burst2(G3) + burst2(D2)
oks = []
def part(name, exp):
    global got
    ok = got[:len(exp)] == exp
    print("PASS" if ok else "FAIL", name)
    if not ok:
        print("  expected", exp.hex()); print("  got     ", got[:len(exp)].hex())
    got = got[len(exp):]
    oks.append(ok)
part("no flag: everything goes through (3gen and 2D ids alike)", free + burst2(set()))
part("flag (3gen): 0x4CC/0x4E8/0x6E7 left out", own)
part("flag (3gen): 0x4CC/0x640/0x6E7 left out, 0x115/0x507/0x3CA/0x49B go through", burst2(G3))
part("flag + .2d marker: 0x115/0x507/0x3CA/0x49B left out, 0x4CC/0x640/0x6E7 go through", burst2(D2))
oks.append(got == b"")
print("PASS" if got == b"" else "FAIL", "nothing else written", got.hex())
log = open(w + "/shim.log").read()
print(log)
need = ("loaded into micommanager_userspace", "CarPlay guides (profile 3gen)", "CarPlay guides (profile 2d)")
for want in need + ("not whole micom frames",):
    print("PASS" if want in log else "FAIL", "log:", want)
sys.exit(0 if all(oks) and all(x in log for x in need) else 1)
PY
