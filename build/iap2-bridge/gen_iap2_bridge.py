#!/usr/bin/env python3
"""Generate iap2_bridge.sh from templates/iap2_bridge.sh.in with build-time values.

Usage: gen_iap2_bridge.py TEMPLATE PATCH_INC CPAAC_INC OUT SSID PSK [HUDSHIM_INC]
Every substitution is asserted so a template edit cannot silently produce a broken script.
"""
import os
import re
import sys


def check_patch_inc(text, path, build, prefix):
    """The include for one firmware build must carry that build's own variable prefix: an old
    unprefixed 260319 copy would silently redefine VBTD_PATCHED_SHA (the 260128 slot)."""
    if not re.search(rf"^{prefix}_PATCHED_SHA=[0-9a-f]{{64}}$", text, re.M):
        sys.exit(f"{path}: not a {build} patch include (no {prefix}_PATCHED_SHA= line) - "
                 f"regenerate it with mkpatch_mac.py <stock> <out> <inc> {prefix if prefix != 'VBTD' else ''}".rstrip())
    others = {"VBTD_260820", "VBTD_260319"} - {prefix}
    for o in sorted(others):
        if re.search(rf"^{o}_", text, re.M):
            sys.exit(f"{path}: {build} patch include also defines {o}_* variables - wrong file")
    if prefix != "VBTD" and re.search(r"^VBTD_(STOCK_SHA|PATCHED_SHA|NPATCH|P\d+_)", text, re.M):
        sys.exit(f"{path}: {build} patch include defines unprefixed VBTD_* variables (old copy) - wrong file")


def main():
    if len(sys.argv) not in (7, 8):
        sys.exit(f"usage: {sys.argv[0]} TEMPLATE PATCH_INC CPAAC_INC OUT SSID PSK [HUDSHIM_INC]")

    tpl, patch_inc, cpaac_inc, out, ssid, psk = sys.argv[1:7]
    hudshim_inc = sys.argv[7] if len(sys.argv) == 8 else None
    patch_260820_inc = os.environ.get(
        "PATCH_260820_INC",
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "vbtd_patch_260820.inc"),
    )
    patch_260319_inc = os.environ.get(
        "PATCH_260319_INC",
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "vbtd_patch_260319.inc"),
    )
    with open(tpl, "r", encoding="utf-8") as f:
        s = f.read()
    with open(patch_inc, "r", encoding="utf-8") as f:
        p = f.read().rstrip("\n")
    with open(patch_260820_inc, "r", encoding="utf-8") as f:
        p260820 = f.read().rstrip("\n")
    with open(patch_260319_inc, "r", encoding="utf-8") as f:
        p260319 = f.read().rstrip("\n")
    check_patch_inc(p, patch_inc, "260128", "VBTD")
    check_patch_inc(p260820, patch_260820_inc, "260820", "VBTD_260820")
    check_patch_inc(p260319, patch_260319_inc, "260319", "VBTD_260319")
    with open(cpaac_inc, "r", encoding="utf-8") as f:
        c = f.read().rstrip("\n")
    if hudshim_inc:
        with open(hudshim_inc, "r", encoding="utf-8") as f:
            h = f.read().rstrip("\n")
    else:
        h = 'HUDSHIM_SHA=""\nHUDSHIM_DLT_SHA=""\nHUDSHIM_REAL=/rw_data/om/mm/libdlt.real.so'

    def sub(old, new, why):
        nonlocal s
        n = s.count(old)
        if n != 1:
            sys.exit(f"substitution '{why}': found {n} occurrences (expected 1)")
        s = s.replace(old, new)

    sub("@@PATCH_INC@@", p, "patch blobs (260128)")
    sub("@@PATCH_260820_INC@@", p260820, "patch blobs (260820)")
    sub("@@PATCH_260319_INC@@", p260319, "patch blobs (260319)")
    sub("@@CPAAC_INC@@", c, "cpaac inc")
    sub("@@HUDSHIM_INC@@", h, "hudshim inc")
    sub("SSID=Ioniq5-CarPlay; PSK=change-me-carplay", f"SSID={ssid}; PSK={psk}", "top SSID/PSK")
    sub("AP_PSK=ChangeMe-OwnerPSK", f"AP_PSK={psk}", "AP_PSK default")
    sub("AP_SSID=IONIQ5-OWNER", f"AP_SSID={ssid}", "AP_SSID default")

    with open(out, "w", encoding="utf-8") as f:
        f.write(s)
    print(f"wrote {out} ({len(s)} bytes)")


if __name__ == "__main__":
    main()
