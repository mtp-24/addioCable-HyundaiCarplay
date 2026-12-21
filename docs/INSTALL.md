# Install (USB-only)

For the **Linux-based Gen5W_L** unit with the **260128** or **260820** build. Android-based Gen5W
variants are a different platform and are not this installer.

## What you need

- a rooted head unit with a jailbreak that runs `payload.sh` from a FAT/exFAT stick (SINON or any
  other USB payload mechanism);
- that stick; optionally a static busybox on it (e.g. `sinon-busybox` or `busybox`) if the unit's
  busybox lacks `sync`/`date` — the payload falls back to `/bin/busybox`;
- the release (`dist/addioCable-HyundaiCarplay-<ver>/`) or this repository;
- macOS (the host scripts use `shasum`, `cmp`, `cp`).

## From the repo (developer/agent)

The upstream `iap2bt`/Opus source is vendored in `third_party/ioniq5-mods/`; the car's proprietary
files are not. Build and release:

1. Collect the user's unit inputs over SSH: `HOST=<ssh-user>@<unit> PORT=2222
   build/iap2-bridge/collect_from_unit.sh` (the account your jailbreak provides; `sinon` is the
   SINON example) — framework, glibc 2.25 libs, stock `vbtd-51`.
2. `build/iap2-bridge/build_iap2bt.sh`, `scripts/build-socketonly-shim.sh`,
   `CPINC=/tmp/cpaac-sock/cpaac.inc build/iap2-bridge/make_bundle.sh` (fresh `AP.txt`).
3. `scripts/make-release.sh`; then the USB steps below.

The end-to-end runbook for an agent is `AGENTS.md`; the from-zero recipe `docs/REPRODUCE.md`.
The proprietary unit files and the AP PSK are never committed or redistributed.

## Install

1. Plug the stick into the Mac: `./install.sh /Volumes/<STICK>`.
   - Interactively choose **1) Apple CarPlay only** (default), **2) Android Auto only**, or **3) Both Apple CarPlay & Android Auto**, or pass `--carplay`, `--aa`, `--both`, or `--mode <carplay|aa|both>` directly.
   - It copies the bundle, backs up the existing `payload.sh`, and arms `deploy` + `mode-<choice>` at the stick root (keeping `SHA256SUMS` intact).
   - It also writes the hotspot passphrase to `iap2_ap.txt` at the root of the stick (`psk=...`,
     24 random characters) unless the stick already has one, which is kept. The release itself
     carries no passphrase: the unit reads it from `iap2_ap.txt` whenever the stick is inserted,
     so keep the stick (and that file) private. To choose your own, edit the `psk=` line (8-63
     characters, no quotes); an `ssid=` line in the same file renames the hotspot.
2. Engine/accessory on, head unit fully started. Insert the stick.
   The payload runs `scripts/preflight.sh` first: root, the stock `vbtd-51` and
   `libCarPlayAppFramework.so` hashes (`260128`, `260820` or `260319`), and the Broadcom Wi-Fi radio. If
   anything differs it writes `INSTALL.log` on the stick and **changes nothing**.
3. Supported unit: the deploy installs `/rw_data/om/iap2/*`, the boot unit and `autostart`, and
   `/rw_data/om/iap2/mode.conf` from the stick's `mode-*` marker (`install.sh` always sets one), then
   reboots. Leave the stick in through that reboot until the
   phone first connects: the hotspot passphrase comes from `iap2_ap.txt` on the stick (the deploy
   also stores an owner-only copy in `/rw_data/om/iap2/iap2_ap.txt`, and the unit remembers the
   configuration that went on air).
4. Pair your phone once over Bluetooth:
   - **iPhone (CarPlay):** receives the 5 GHz AP credentials via iAP2 and starts Wireless CarPlay.
   - **Android (Android Auto):** with Wireless Android Auto enabled in Android Auto settings, receives
     the 5 GHz AP credentials via Bluetooth WPP and starts Wireless Android Auto.
   - The AP is `IONIQ6-CarPlay` (or `Inster-CarPlay` on Hyundai Inster, or the `ssid=` from
     `iap2_ap.txt`); its passphrase is the `psk=` line of `iap2_ap.txt` on the stick, which the
     phone gets over Bluetooth - you only need it to join the hotspot from another device. A
     release built with `scripts/make-release.sh --with-psk` (named `-PRIVATE`) embeds the build's
     passphrase instead; never share that one.
5. **Switch modes later (offline):** create an empty `mode-carplay`, `mode-aa`, or `mode-both` file
   at the root of the stick and insert it in the car: that alone updates
   `/rw_data/om/iap2/mode.conf` and reboots. `./install.sh --carplay|--aa|--both /Volumes/<STICK>`
   also sets the mode, but it re-arms a full deploy of the bundle with it. Without a mode file the
   saved mode stays (none saved = CarPlay). A stick can also carry `iap2_mode.conf` with one line
   `mode=carplay|aa|both`: it overrides the saved mode whenever the bridge starts with that stick
   mounted (a boot sees it only if the stick is already mounted by then).
6. Verify: `INSTALL.log` ends with `OK: supported`; `collected/` and
   `/rw_data/om/iap2-bridge-boot.log` show the milestones (wireless mode, shim, patched vbtd, AP,
   `iap2bt`).

## Logs

- `INSTALL.log` — the preflight verdict (kept on the stick).
- `CONTROL.log` — every payload action.
- `collected/` — the `collect` marker; `diag/system.txt` has load, OEM apps, `wl`/`iw`,
  channel/`chanim` stats (used for the audio-stutter work).

## Uninstall

Pick whichever is easiest — the vendor rootfs is untouched:

- **No terminal (Windows, macOS, Linux, phone):** create an empty file named `uninstall` or
  `uninstall.txt` at the root of your CarPlay USB stick and insert it in the car (engine/accessory
  on). It removes the boot unit, `autostart`, the bundle, and logs, writes `UNINSTALLED.txt`,
  restores `payload.sh.before-carplay` if present, and reboots to stock.
- **macOS / Linux script:** `./uninstall.sh` (auto-detects the stick) or
  `./install.sh --uninstall /Volumes/<STICK>`, then insert it in the car.
- **Over SSH (no USB stick needed):** `sh /rw_data/om/iap2/iap2_bridge.sh uninstall`.

## Notes

- The car's Wi-Fi client and the AP share the radio: leave the stock Wi-Fi client off.
- Keep the car in READY while installing/testing; the 12 V battery drains otherwise.
- A re-deploy is idempotent.
- Community mod on a rooted unit: no warranty, at your own risk.
