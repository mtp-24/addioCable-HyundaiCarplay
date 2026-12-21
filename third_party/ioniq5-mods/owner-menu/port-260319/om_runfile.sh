#!/bin/sh
# om_runfile.sh <path> - run one file from the USB stick as root (the Owner page's Run from USB).
# om_svc has already checked the path; it is checked again here (readlink -f onto a USB mount,
# a regular file). The stick is usually noexec, so the file is copied to menu/run first and run
# from there (a #! line or an ELF binary; sh as the fallback). Output: menu/log/usb-run.log
# (the first 1 MB of output), then a pop-up with its RESULT: line or last line.
set -u
D=$(dirname "$0")
. "$D/om_lib.sh"
L=$MLOG/usb-run.log
t0=$(date +%s)
rc=0
if ! F=$(usb_path_ok "${1:-}"); then
  mlog "$L" "refused: not a file on a USB mount"; exit 2
fi
base=$(basename "$F" | tr -cd 'A-Za-z0-9._-' | cut -c1-80); [ -n "$base" ] || base=usb-file
# one run at a time (runfile.fifo / .part / .rc are shared): a second tap gets a "busy" pop-up
LK=$RUN/runfile.lock
if ! mkdir "$LK" 2>/dev/null; then
  lp=""; read -r lp 2>/dev/null < "$LK/pid"
  case "$lp" in ''|*[!0-9]*) lp=0 ;; esac
  if [ "$lp" != 0 ] && kill -0 "$lp" 2>/dev/null; then
    mlog "$MLOG/om_svc.log" "runfile: busy (pid $lp still running) - $base not started"
    OM_POPUP_WAIT=10 sh "$D/om_popup.sh" "Run from USB - busy" "another program from the stick is still running - try again when it has finished" 6000 >/dev/null 2>&1
    exit 0
  fi
  rm -rf "$LK"; mkdir "$LK" 2>/dev/null || exit 0   # stale lock (its run is gone): taken over
fi
echo $$ > "$LK/pid"
RD=$MENU/run
# the copy in /rw_data never outlives the run (a daemon the program left running keeps its open file)
trap 'rm -f "$RD/$base"; rm -rf "$LK"' EXIT
mkdir -p "$RD" 2>/dev/null; rm -f "$RD"/* 2>/dev/null
# /rw_data must not fill up: at most 64 MB, and only with 100 MB of free space left after the copy
MAXKB=65536; MARGINKB=102400
fkb=$(( ( $(wc -c 2>/dev/null < "$F" || echo 0) + 1023 ) / 1024 ))
freekb=$(df -Pk "$MENU" 2>/dev/null | awk 'NR > 1 && $(NF - 2) ~ /^[0-9]+$/ { a = $(NF - 2) } END { print a + 0 }')
if [ "$fkb" -gt "$MAXKB" ] || [ "$fkb" -gt $((freekb - MARGINKB)) ]; then
  why="$((fkb / 1024)) MB file, $((freekb / 1024)) MB free on /rw_data (limit 64 MB, 100 MB must stay free)"
  { echo "[$(date 2>/dev/null)] refused: $F - $why"; } > "$L"; label "$L"
  mlog "$MLOG/om_svc.log" "runfile: $base refused - $why"
  OM_POPUP_WAIT=10 sh "$D/om_popup.sh" "Run from USB - $base not run" "too big for /rw_data: $why" 12000 >/dev/null 2>&1
  exit 0
fi
CAP=1048576; FIFO=$RUN/runfile.fifo; RCF=$RUN/runfile.rc; PART=$RUN/runfile.part
rm -f "$FIFO" "$RCF" "$PART" "$RUN/runfile.out"
{ echo "[$(date 2>/dev/null)] run: $F (uid $(id -u))"; } > "$L"
if ! cp "$F" "$RD/$base" 2>/dev/null; then
  rm -f "$RD/$base"; echo "copy to $RD failed" >> "$L"; rc=2
elif ! mkfifo -m 600 "$FIFO" 2>/dev/null; then
  echo "mkfifo $FIFO failed" >> "$L"; rc=2
else
  chmod 700 "$RD/$base" 2>/dev/null
  echo "--- exec $base ---" >> "$L"
  # the program's output goes through a FIFO to a drainer that keeps the first 1 MB and then
  # never stops reading (the rest goes to /dev/null): nothing grows in /run, no limit is inherited,
  # and a daemon the program leaves behind only keeps that "cat > /dev/null" alive
  # dd bs=1, not head -c: head buffers its output (stdio), so with a daemon still holding the FIFO
  # the last lines (RESULT:) would sit in its buffer; dd bs=1 writes every byte at once and stops at
  # exactly 1 MB (the car's dd has no iflag=fullblock, so a bigger bs would count short reads)
  { dd bs=1 count="$CAP" of="$PART" 2>/dev/null; cat > /dev/null; } < "$FIFO" &
  dp=$!
  ( "$RD/$base"; r=$?
    if [ $r -eq 126 ] || [ $r -eq 127 ]; then echo "(direct exec rc=$r; retrying via sh)"; sh "$RD/$base"; r=$?; fi
    echo "$r" > "$RCF" ) < /dev/null > "$FIFO" 2>&1 &
  mp=$!
  wait "$mp" 2>/dev/null
  rm -f "$FIFO"   # open ends stay valid; nothing new can attach
  # the drainer ends at EOF; a daemon still holding the write end keeps it open - wait at most ~2 s
  i=0; while [ $i -lt 20 ] && kill -0 "$dp" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  rc=$(cat "$RCF" 2>/dev/null); case "$rc" in ''|*[!0-9]*) rc=1 ;; esac
  cat "$PART" >> "$L" 2>/dev/null
  [ "$(( $(wc -c 2>/dev/null < "$PART" || echo 0) + 0 ))" -ge "$CAP" ] && printf '\n[output cut at 1 MB]\n' >> "$L"
  rm -f "$RCF" "$PART"   # a drainer still running writes at most 1 MB in all, to the unlinked file
fi
echo "[exit $rc]" >> "$L"
label "$L"; sync 2>/dev/null
# the result pop-up (none when the script showed one of its own while it ran)
[ "$(( $(stat -c %Y "$MLOG/popup.log" 2>/dev/null || echo 0) + 0 ))" -ge "$t0" ] && exit 0
s=$(grep -a "RESULT:" "$L" 2>/dev/null | tail -n 1 | sed 's/.*RESULT: *//')
[ -n "$s" ] || s=$(grep -a -v '^\[exit ' "$L" 2>/dev/null | grep -a '[^[:space:]]' | tail -n 1)
if [ "$rc" = 0 ]; then t="$base - finished"; else t="$base - FAILED (exit $rc)"; fi
sleep 2
OM_POPUP_WAIT=10 sh "$D/om_popup.sh" "$t" "${s:-no output} - Owner > Logs: menu/log/usb-run.log" 12000 >/dev/null 2>&1
exit 0
