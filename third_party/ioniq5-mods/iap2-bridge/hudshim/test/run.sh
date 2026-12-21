#!/bin/bash
# desk test of libhudshim.so's write() interposer and frame filter (host build): a pty stands in for
# the micom UART, test/fake_mm.c (named micommanager_userspace) for micommanager.
set -eu
D=$(cd "$(dirname "$0")/.." && pwd)
W=${1:-$(mktemp -d)}; mkdir -p "$W"; rm -rf "$W"/*
gcc -shared -fPIC -O2 -Wall -Wextra -fvisibility=hidden -Wl,-soname,libhudshim_host.so \
  -DSHIM_TTY="\"$W/tty\"" -DSHIM_FLAG="\"$W/flag\"" -DSHIM_LOG="\"$W/shim.log\"" \
  -DSHIM_CENSUS_ON="\"$W/census.on\"" -DSHIM_CENSUS="\"$W/census.txt\"" -DCENSUS_EVERY=2 -DCENSUS_TEST_HOOK \
  -o "$W/libhudshim_host.so" "$D/hudshim.c" -ldl
mkdir -p "$W/c"
gcc -O2 -Wall -Wextra -o "$W/c/micommanager_userspace" "$D/test/census.c" -L"$W" -Wl,--no-as-needed -lhudshim_host -Wl,-rpath,"$W"
mkdir -p "$W/c2"
gcc -O2 -Wall -Wextra -o "$W/c2/micommanager_userspace" "$D/test/census2.c" -L"$W" -Wl,--no-as-needed -lhudshim_host -Wl,-rpath,"$W"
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
# the same partial-write and errno cases with the census on (filter mode): every expectation is unchanged
: > "$W/census.on"
python3 -I -c 'import os,sys,tty; m,s=os.openpty(); tty.setraw(s); os.symlink(os.ttyname(s), sys.argv[1]+"/tty"); os.set_inheritable(m,True); os.set_inheritable(s,True); r=os.spawnv(os.P_WAIT, sys.argv[1]+"/p/micommanager_userspace", ["mm", sys.argv[1]+"/tty", sys.argv[1]+"/flag"]); os.unlink(sys.argv[1]+"/tty"); sys.exit(r)' "$W" \
  && echo "PASS partial-write cases with the census on" || { echo "FAIL partial-write cases with the census on"; exit 1; }
grep -q "census on (" "$W/shim.log" && echo "PASS census was on in that run" || { echo "FAIL census not on in the partial run"; exit 1; }
rm -f "$W/census.on" "$W/census.txt" "$W/census.txt.new" "$W/flag" "$W/flag.2d" "$W/shim.log"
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

# census: off by default (the runs above had no census.on), then census.c with it off, on, record-only
[ ! -e "$W/census.txt" ] && echo "PASS census off by default: no census file" || { echo "FAIL census file without census.on"; exit 1; }
python3 -I - "$W" <<'PY'
import os, sys, subprocess, tty, select
w = sys.argv[1]
oks = []
def ck(ok, name, extra=""):
    print("PASS" if ok else "FAIL", name, "" if ok else extra)
    oks.append(bool(ok))
def run(mode, prog="c", extra=()):
    for f in ("census.txt", "census.txt.new", "census.on", "flag"):
        try: os.unlink(w + "/" + f)
        except FileNotFoundError: pass
    if mode != "off":
        open(w + "/census.on", "w").write("" if mode == "filter" else " record-only \n")
    out = w + "/c/" + mode + "".join(extra); os.makedirs(out, exist_ok=True)
    m, s = os.openpty(); tty.setraw(s)
    try: os.unlink(w + "/tty")
    except FileNotFoundError: pass
    os.symlink(os.ttyname(s), w + "/tty")
    p = subprocess.Popen([w + "/" + prog + "/micommanager_userspace", w + "/tty", w + "/flag", w + "/census.txt", out, *extra])
    got = b""
    while True:
        r, _, _ = select.select([m], [], [], 1.0)
        if r: got += os.read(m, 4096)
        elif p.poll() is not None: break
    os.close(m); os.close(s)
    ck(p.returncode == 0, mode + ": test program ran")
    rd = lambda f: open(out + "/" + f, "rb").read() if os.path.exists(out + "/" + f) else None
    return got, rd
def parse(t):
    hdr, rows, tl = [], {}, []
    for l in t.decode().splitlines():
        if l.startswith("#"): hdr.append(l)
        elif l.startswith("T "): tl.append(l.split()[1:])
        else:
            f = l.split(); rows[(f[0], f[1])] = f
    return hdr, rows, tl
off, rd = run("off")
ck(off == rd("expect.bin") and off != rd("input.bin"), "census off: filter output as expected")
ck(not os.path.exists(w + "/census.txt") and rd("snap1") is None, "census off: no census file written")
on, rd = run("filter")
ck(on == off, "census on: filter output byte-identical to census off", on.hex() + " vs " + off.hex())
s1, s3, s33, s4 = (rd("snap%d" % i) for i in (1, 3, 33, 4))
ck(s1 is None, "census on: no file during start-up (first one an interval after load)")
ck(s3 is not None and s33 == s3, "census on: written after the interval, not rewritten inside it")
ck(s4 is not None and s4 != s3, "census on: rewritten after the next interval (2 s here)")
ck(oct(os.stat(w + "/census.txt").st_mode & 0o777) == "0o644" and not os.path.exists(w + "/census.txt.new"),
   "census file 0644, no .new left behind")
hdr, r, tl = parse(s3)
print("\n".join(s3.decode().splitlines()))
ck(" mode filter " in hdr[0] and " state own profile 3gen " in hdr[0], "header: mode filter, state own, profile 3gen", hdr[0])
ck("unparsed_writes 1 unparsed_bytes 5" in hdr[1], "header: the 5 bytes of 'hello' counted as not whole frames", hdr[1])
ck(hdr[1].endswith(" missed 0") and "writes 11 frames 14 " in hdr[1], "header: writes/frames counted, missed 0", hdr[1])
ck(any("dropped own_first_s" in l for l in hdr), "column header names dropped")
ck(hdr[3].startswith("# timeline") and s3.decode().index("\nT ") < s3.decode().index("\n0x"), "timeline section comes before the rows")
D = "- - - - -".split()
def row(k): return r.get(k, [])[2:]
c = row(("0x4CC", "can"))
ck(c[:3] == ["3", "2", "3"], "0x4CC: own 3 free 2 dropped 3", c)
ck(c[5:8] == ["1", "0102030405060708", "0102030405060708"], "0x4CC own: 1 distinct, first/last payload", c)
ck(c[10:13] == ["2", "0800001e00000000", "0800002d00000000"], "0x4CC free: 2 distinct, first p1 last p2", c)
ck(float(c[3]) <= float(c[4]) and float(c[8]) <= float(c[9]) <= float(c[3]), "0x4CC: first_s/last_s ordered", c)
c = row(("0x4D8", "can")); ck(c[:3] == ["2", "1", "0"] and c[5] == "1", "0x4D8 (no nav id): own 2 free 1 dropped 0", c)
c = row(("0x4E8", "can")); ck(c[:3] == ["1", "0", "1"] and c[8:] == D and c[6] == "ffffff1effff6000", "0x4E8: own 1 dropped 1, free unseen", c)
c = row(("0x507", "can")); ck(c[:3] == ["1", "0", "0"], "0x507 (2D id) under 3gen: own 1 dropped 0", c)
c = row(("0x6E7", "tp")); ck(c[:3] == ["1", "1", "1"] and c[6] == "f00000" and c[11] == "f00000", "0x6E7 tp: own 1 free 1 dropped 1, payload f00000", c)
c = row(("0x680", "tp")); ck(c[:3] == ["0", "1", "0"] and c[11] == bytes(range(0xA0, 0xB0)).hex(), "0x680 tp: 20-byte payload kept as its first 16", c)
c = row(("02:9d", "msg")); ck(c[:3] == ["0", "1", "0"] and c[11] == ".", "02:9d msg frame counted, empty payload", c)
keys = list(r)
ck(keys[-1] == ("02:9d", "msg") and [k[0] for k in keys[:-1]] == sorted(k[0] for k in keys[:-1]), "rows sorted by id, msg last")
ck([t[1] for t in tl] == ["free", "own"], "snap3 timeline: free, own", tl)
hdr4, r4, tl4 = parse(s4)
ck(r4[("0x4CC", "can")][2:5] == ["3", "3", "3"] and r4[("0x4D8", "can")][2:4] == ["3", "2"], "snap4: free counts went on", r4[("0x4CC", "can")])
ck([t[1] for t in tl4] == ["free", "own", "free"] and " state free profile - " in hdr4[0], "snap4: timeline free, own, free; state free", tl4)
rec, rd = run("record")
ck(rec == rd("input.bin") and rec != off, "record-only: every byte written exactly as given (nothing left out)")
hdr, rr, tl = parse(rd("snap3"))
ck(" mode record-only " in hdr[0] and any("would_drop own_first_s" in l for l in hdr), "record-only: header mode, column would_drop", hdr[0])
ck(rr[("0x4CC", "can")][2:5] == ["3", "2", "3"] and rr[("0x4E8", "can")][2:5] == ["1", "0", "1"] and
   rr[("0x6E7", "tp")][2:5] == ["1", "1", "1"] and rr[("0x4D8", "can")][2:5] == ["2", "1", "0"] and
   rr[("0x507", "can")][2:5] == ["1", "0", "0"], "record-only: own/free and would_drop counts as in filter mode")
ck([t[1] for t in tl] == ["free", "own"], "record-only: timeline free, own", tl)
log = open(w + "/shim.log").read()
ck("RECORD-ONLY" in log and "filtering as usual" in log, "log: census mode noted at load")
# the census lock busy (held by the test): writes go out unchanged but count as missed, and a due
# rewrite is skipped while it is held
got, rd = run("filter", "c2", ("missed",))
fr = bytes.fromhex("aa04000b04d8" "08ff13ffff7fffffff")
x = 0
for c in fr: x ^= c
fr += bytes([x])
ck(got == fr * 7, "lock busy: all 7 writes went out unchanged", got.hex())
ck(rd("snapA") is None, "lock busy: the due rewrite was skipped (no file)")
hdr, rm, _ = parse(rd("snapB") or b"")
ck(bool(hdr) and "writes 3 " in hdr[1] and hdr[1].endswith(" missed 4") and rm.get(("0x4D8", "can"), [])[2:4] == ["0", "3"],
   "lock busy: 4 writes missed, the 3 after it counted", hdr[1] if hdr else "no file")
# more ids than kept, rows past the size cap: rows cut, timeline whole, file < 64 KiB
got, rd = run("filter", "c2", ("big",))
t = rd("snapC") or b""
hdr, rb, tl = parse(t)
ck(0 < len(t) < 65536 and any(l.startswith("# truncated: ") for l in hdr), "big: rows cut with a note, file %d bytes" % len(t))
ck(bool(hdr) and "ids 384 ids_not_kept 32 " in hdr[1], "big: 384 ids kept, 32 frames of 16 more ids not kept", hdr[1] if hdr else "")
ck([x[1] for x in tl] == ["free", "own"] and hdr[3].startswith("# timeline (last 2 of 2)"), "big: timeline complete", tl)
ck(len(got) == 801 * 25, "big: all 801 frames written (no nav ids)", len(got))
sys.exit(0 if all(oks) else 1)
PY
