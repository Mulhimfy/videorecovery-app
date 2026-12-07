#!/usr/bin/env bash
# Seeds an emulator with videos the way phones really lose them (the system trash, a gallery bin, an
# unfinished camera recording, a gallery video whose end is missing, a status video in a hidden folder),
# then drives Video Recovery: onboarding, a scan, recovery, the Fix tool on the unfinished recording,
# the trash countdown and settings. Taps go by the labels the app exposes to accessibility.
#   run.sh <apk> <out dir> <folder of sample jpgs>
APK=$1
OUT=$2
PICS_DIR=$3
PKG=com.videorecovery.app
mkdir -p "$OUT"
LOG="$OUT/steps.txt"
say() { echo "$*" | tee -a "$LOG"; }
mark() { adb shell log -t SMOKE "phase $1" >/dev/null 2>&1; say "phase $1"; }

adb wait-for-device
adb logcat -v time > "$OUT/logcat_live.txt" 2>&1 &
LOGCAT_PID=$!
adb shell settings put global hide_error_dialogs 1
adb shell input keyevent KEYCODE_HOME
sleep 20
adb shell am broadcast -a android.intent.action.CLOSE_SYSTEM_DIALOGS >/dev/null 2>&1 || true
read -r W H <<<"$(adb shell wm size | grep -oE '[0-9]+x[0-9]+' | tail -1 | tr x ' ')"
SDK=$(adb shell getprop ro.build.version.sdk | tr -d '\r')
say "screen ${W}x${H} sdk $SDK"

# ---- seed ----
S=$(mktemp -d)
NOW=$(date +%s)
EXP=$((NOW + 20 * 86400))
SOON=$((NOW + 2 * 86400))
F="ffmpeg -loglevel error -y"
mapfile -t PICS < <(ls "$PICS_DIR"/*.jpg | head -6)
# Camera-like clips: H.264 + AAC, no B-frames, index at the end.
clip() { $F -loop 1 -i "$1" -f lavfi -i "sine=frequency=$3:sample_rate=48000" -t "$4" -vf "scale=640:360,zoompan=z='1+0.002*on':d=1:s=640x360,format=yuv420p" -r 30 \
  -c:v libx264 -bf 0 -g 30 -c:a aac -ac 2 -b:a 96k "$2"; }
clip "${PICS[0]}" "$S/a.mp4" 440 4
clip "${PICS[1]}" "$S/b.mp4" 330 5
clip "${PICS[2]}" "$S/c.mp4" 550 6
clip "${PICS[3]}" "$S/ref.mp4" 220 3
clip "${PICS[4]}" "$S/long.mp4" 660 9
python3 - "$S" <<'PY'
import struct, sys, os
d = sys.argv[1]
def boxes(b):
    p = 0
    while p + 8 <= len(b):
        size, typ = struct.unpack('>I4s', b[p:p + 8])
        if size == 1: size = struct.unpack('>Q', b[p + 8:p + 16])[0]
        if size == 0: size = len(b) - p
        yield typ.decode('latin1'), p, size
        p += size
b = open(os.path.join(d, 'long.mp4'), 'rb').read()
top = {t: (p, s) for t, p, s in boxes(b)}
# Unfinished recording: the phone died while filming, so the index (moov, written last) never came.
mp = top['moov'][0]
assert mp > top['mdat'][0], 'expected the index after the data'
open(os.path.join(d, 'pending.mp4'), 'wb').write(b[: int(mp * 0.9)])
PY
$F -i "$S/c.mp4" -c copy -movflags +faststart "$S/fast.mp4"
head -c $(( $(stat -c %s "$S/fast.mp4") * 6 / 10 )) "$S/fast.mp4" > "$S/cut.mp4"
touch -d '3 hours ago' "$S/pending.mp4"
ls -la "$S" | tee -a "$LOG"
mk() { adb shell mkdir -p "\"$1\""; }
push() { adb push "$1" "$2" >/dev/null && say "seeded $2"; }
mk /sdcard/DCIM/Camera
push "$S/a.mp4" "/sdcard/DCIM/Camera/.trashed-$EXP-VID_20261120_101500.mp4"
push "$S/b.mp4" "/sdcard/DCIM/Camera/.trashed-$SOON-VID_20261118_181200.mp4"
push "$S/ref.mp4" "/sdcard/DCIM/Camera/VID_20261201_090000.mp4"
push "$S/pending.mp4" "/sdcard/DCIM/Camera/.pending-$EXP-VID_20261205_200000.mp4"
adb shell touch -d "\"$(date -d '3 hours ago' '+%Y-%m-%d %H:%M:%S')\"" "/sdcard/DCIM/Camera/.pending-$EXP-VID_20261205_200000.mp4" 2>/dev/null || true
push "$S/cut.mp4" "/sdcard/DCIM/Camera/VID_20261130_120000.mp4"
mk /sdcard/Android/.Trash/com.sec.android.gallery3d/1698765432000
push "$S/c.mp4" "/sdcard/Android/.Trash/com.sec.android.gallery3d/1698765432000/a1b2c3d4e5f60718293a"
ST="/sdcard/Android/media/com.whatsapp/WhatsApp/Media/.Statuses"
mk "$ST"
push "$S/a.mp4" "$ST/8f2a91c0d1e3.mp4"
rm -rf "$S"

for k in window_animation_scale transition_animation_scale animator_duration_scale; do adb shell settings put global $k 0; done
adb shell settings put system haptic_feedback_enabled 0

# ---- install, grant ----
adb install -r "$APK" | tail -1 | tee -a "$LOG"
adb shell appops set --uid $PKG MANAGE_EXTERNAL_STORAGE allow
adb shell appops get $PKG MANAGE_EXTERNAL_STORAGE | tee -a "$LOG"
[ "$SDK" -ge 33 ] && adb shell pm grant $PKG android.permission.POST_NOTIFICATIONS

shot() {
  sleep "${2:-0}"
  timeout 20 adb exec-out screencap -p > "$OUT/$1.png"
  say "shot $1 ($(stat -c %s "$OUT/$1.png") bytes)"
}
alive() { [ "$(timeout 10 adb get-state 2>/dev/null)" = device ]; }
dump() {
  rm -f "$OUT/ui.xml"
  timeout 25 adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1
  timeout 10 adb exec-out cat /sdcard/ui.xml > "$OUT/ui.xml" 2>/dev/null
}
# tap the centre of the first node whose text or content-desc contains $1 (case-insensitive; "=x" = exactly x)
tap() {
  local want=$1 tries=${2:-4}
  alive || { say "device gone before '$want'"; return 1; }
  for _ in $(seq "$tries"); do
    dump
    local b
    b=$(python3 - "$want" "$OUT/ui.xml" <<'PY'
import re, sys
want, path = sys.argv[1].lower(), sys.argv[2]
exact = want.startswith('=')  # "=Allow": the whole label, not a part of a longer text
want = want.lstrip('=')
try:
    xml = open(path, encoding='utf-8', errors='ignore').read()
except OSError:
    sys.exit()
for node in re.findall(r'<node [^>]*>', xml):
    t = re.search(r' text="([^"]*)"', node); d = re.search(r' content-desc="([^"]*)"', node)
    label = ((t.group(1) if t else '') + ' ' + (d.group(1) if d else '')).replace('&#10;', ' ').lower()
    if (label.strip() == want) if exact else (want in label):
        m = re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', node)
        if m:
            x1, y1, x2, y2 = map(int, m.groups())
            if x2 - x1 < 4 or y2 - y1 < 4:
                continue
            print((x1 + x2) // 2, (y1 + y2) // 2)
            break
PY
)
    if [ -n "$b" ]; then
      adb shell input tap $b
      say "tap '$want' at $b"
      return 0
    fi
    sleep 2
  done
  say "NOT FOUND: '$want'"
  return 1
}
back() { adb shell input keyevent KEYCODE_BACK; sleep 2; }

# ---- drive ----
adb shell am start -W -n $PKG/.MainActivity --ez lagwatch true | tail -1 | tee -a "$LOG"
shot 01_onboarding 8
tap "Allow access"; shot 02_alerts 3
tap "Not now" 2 || say "alerts step not shown (notifications already allowed)"; shot 03_home 3
mark scan
tap "=Scan" 3 || tap "Scan"; shot 04_scanning 2
sleep 20
shot 05_results 2
grep -h "VideoRecovery.*scan:" "$OUT/logcat_live.txt" | tail -1 | tee -a "$LOG"
tap "Recover all" 3 || tap "Recover" 3
sleep 4; shot 06_untrash_ask 0
# Android asks once to take the phone-trash videos out of its trash.
tap "=Allow" 3 || say "no system restore question"
sleep 8; shot 06_recovered 1
{ adb shell ls -la "/sdcard/Movies/Video\ Recovery"; adb shell ls -la /sdcard/DCIM/Camera; } > "$OUT/recovered_files.txt" 2>&1
cat "$OUT/recovered_files.txt" | tee -a "$LOG"
tap "Done" 3; sleep 2
back
mark fix
tap "=Tools"; shot 06b_tools 2
tap "Fix a video"; shot 07_fix_pick 3
tap "VID_20261205_200000" 3; sleep 6; shot 08_fix_look 1
tap "Fix it" 3; sleep 4; shot 09_fixing 0
sleep 20; shot 10_fixed 1
grep -hE "E/flutter|VideoRecovery" "$OUT/logcat_live.txt" | tail -5 | tee -a "$LOG"
tap "Save to gallery" 3; sleep 4; shot 11_fix_saved 1
adb shell ls -la "/sdcard/Movies/Video\ Recovery" > "$OUT/after_fix_files.txt" 2>&1
cat "$OUT/after_fix_files.txt" | tee -a "$LOG"
back
mark broken
tap "Fix a video"; sleep 3
tap "VID_20261130_120000" 3; sleep 6; shot 12_cut_look 1
tap "Fix it" 3; sleep 15; shot 13_cut_fixed 1
back
mark xray
tap "X-ray" 3; shot 13b_xray_pick 2
back
mark bin
tap "=Trash"; shot 14_bin 4
tap "=Tools" 3
tap "Memory card. " 3 || tap "=Memory card"; shot 15_card 3
back
mark saved
tap "=Saved"; shot 16_saved 4
tap "VID_" 3 && { sleep 3; shot 16b_viewer 1; tap "=X-ray" 3 && { sleep 4; shot 16c_xray 1; back; }; back; }
tap "=Recover" 3
tap "Settings"; shot 17_settings 3
tap "Send a sample alert"; sleep 3
adb shell cmd statusbar expand-notifications 2>/dev/null; sleep 3; shot 18_alert 1
adb shell cmd statusbar collapse 2>/dev/null; sleep 1
back
adb shell cmd jobscheduler run -f $PKG 4711 > "$OUT/guard_job.txt" 2>&1 || true
sleep 6
adb shell dumpsys notification --noredact | grep -A3 "pkg=$PKG" | head -30 > "$OUT/notifications.txt" 2>&1 || true
mark end

python3 - "$OUT/logcat_live.txt" > "$OUT/lag.txt" <<'PY'
import re, sys
phase, order, stats = 'start', ['start'], {}
for line in open(sys.argv[1], encoding='utf-8', errors='ignore'):
    m = re.search(r'SMOKE[^:]*: phase (\S+)', line)
    if m:
        phase = m.group(1)
        if phase not in order: order.append(phase)
        continue
    m = re.search(r'lagwatch max=(\d+) n=(\d+) over100=(\d+) over500=(\d+)', line)
    if m:
        mx, n, o1, o5 = map(int, m.groups())
        s = stats.setdefault(phase, [0, 0, 0, 0, 0])
        s[0] = max(s[0], mx); s[1] += n; s[2] += o1; s[3] += o5; s[4] += 1
print('phase                 worst_ms  samples  over100ms  over500ms')
for p in order:
    if p in stats:
        s = stats[p]
        print(f'{p:<20} {s[0]:>9} {s[1]:>8} {s[2]:>10} {s[3]:>10}')
PY
cat "$OUT/lag.txt" | tee -a "$LOG"
timeout 20 adb shell dumpsys meminfo $PKG | grep -E "TOTAL|Java Heap|Native Heap|Graphics" > "$OUT/meminfo.txt" || true
kill $LOGCAT_PID 2>/dev/null || true
grep -E "FATAL EXCEPTION|E/flutter|ANR in|AndroidRuntime" "$OUT/logcat_live.txt" | head -120 > "$OUT/errors.txt" || true
say "errors: $(wc -l < "$OUT/errors.txt")"
exit 0
