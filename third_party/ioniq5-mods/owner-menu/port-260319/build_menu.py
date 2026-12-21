#!/usr/bin/env python3
"""Stage the Owner menu (Kia Sportage 260319 port) for menu_install.sh.

    python3 -I build_menu.py --rootfs <firmware dump root> [--out DIR] [--ssh-key FILE] [--dropbear FILE]

--rootfs   the owner's own firmware dump (read only): the stock home-screen QML is patched from it.
           Default: $ROOTFS, else third_party/ioniq5-mods/firmware-inputs.
--out      default build/owner-menu/out/menu (git-ignored: it holds patched copies of the car's
           own QML, which are never committed or published).
--ssh-key  an OpenSSH public key for root SSH (copied as ssh/authorized_keys)
--dropbear a static dropbearmulti for the unit (copied as ssh/dropbearmulti)

Copy the whole out directory to the stick (or to /tmp on the unit) and run, as root on the unit:
    sh menu_install.sh            # files only
    sh menu_install.sh --enable   # files + iap2_bridge.sh menu-on
"""
import argparse, os, shutil, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", "..", ".."))
SCRIPTS = ["om_lib.sh", "om_svc.sh", "om_handler.sh", "om_popup.sh", "om_logs.sh", "om_runfile.sh",
           "om_starkey.sh", "om_ssh.sh", "om_canlog.sh", "om_carplay.sh", "menu_install.sh"]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rootfs", default=os.environ.get("ROOTFS", os.path.join(HERE, "..", "..", "firmware-inputs")))
    ap.add_argument("--out", default=os.path.join(REPO, "build", "owner-menu", "out", "menu"))
    ap.add_argument("--ssh-key")
    ap.add_argument("--dropbear")
    a = ap.parse_args()

    out = os.path.abspath(a.out)
    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(out)
    subprocess.run([sys.executable, "-I", os.path.join(HERE, "mod_260319.py"), a.rootfs, out], check=True)
    for f in SCRIPTS:
        dst = os.path.join(out, f)
        shutil.copyfile(os.path.join(HERE, f), dst)
        os.chmod(dst, 0o755)
        subprocess.run(["sh", "-n", dst], check=True)
    if a.ssh_key or a.dropbear:
        os.makedirs(os.path.join(out, "ssh"))
    if a.ssh_key:
        key = open(a.ssh_key).read().strip()
        assert key.startswith(("ssh-ed25519 ", "ssh-rsa ", "ecdsa-")) and "PRIVATE" not in key, "--ssh-key must be a PUBLIC key"
        open(os.path.join(out, "ssh", "authorized_keys"), "w").write(key + "\n")
    if a.dropbear:
        b = open(a.dropbear, "rb").read()
        assert b[:4] == b"\x7fELF", "--dropbear is not an ELF binary"
        open(os.path.join(out, "ssh", "dropbearmulti"), "wb").write(b)
    print("staged", out)
    print("next (on the unit, as root):  sh menu_install.sh --enable")


if __name__ == "__main__":
    main()
