#!/usr/bin/env bash
# Frame pacing while in use: flings the list up and down N times (default 16) and reports how many
# of Tempo's frames came a vsync or more late, from its late-frame log (src/pacing.zig, debug.tempo.late).
# Run with Tempo in the foreground on the Tasks tab (a list long enough to scroll).
set -euo pipefail
guard() {
  adb shell dumpsys activity activities | grep -m1 topResumedActivity | grep -q "io.github.fakelozic.tempo/" ||
    { echo "scroll: Tempo is not in the foreground; stopping" >&2; exit 1; }
}
# Needs Tempo's late-frame log (src/pacing.zig); switching it on restarts Tempo.
if [[ ! $(adb shell getprop debug.tempo.late | tr -d '\r') =~ ^[12]$ ]]; then
  adb shell setprop debug.tempo.late 1
  adb shell am force-stop io.github.fakelozic.tempo
  adb shell am start -W -n io.github.fakelozic.tempo/android.app.NativeActivity >/dev/null
  sleep 2
  guard; adb shell input tap 590 2280; sleep 1   # the Tasks tab
fi
n=${1:-16}
layer=$(adb shell dumpsys SurfaceFlinger --list | grep -m1 "^VRI-io.github.fakelozic.tempo/" | tr -d '\r')
adb logcat -c
# SurfaceFlinger keeps only the last ~60 frames' present times, so sample it all along.
sf=$(mktemp -p "${TMPDIR:-.}" sf.XXXXXX)
( while :; do adb shell dumpsys SurfaceFlinger --latency "$layer" | tr -d '\r' | awk 'NR > 1 && NF == 3 && $2 > 0 && $2 < 9e18 { print $2 }'; sleep 0.25; done >"$sf" ) &
sampler=$!
for ((i = 0; i < n; i++)); do
  guard
  if ((i % 2 == 0)); then adb shell input swipe 540 1900 540 900 120; else adb shell input swipe 540 900 540 1900 120; fi
  sleep 0.9
done
sleep 1
kill $sampler; wait $sampler 2>/dev/null || true
# On screen: gaps between frames shown during a fling (under 60 ms; longer is the list at rest).
sort -un "$sf" | awk '
  # A fling starts from rest; its first few frames follow the touch events, not the animation.
  NR > 1 { g = ($1 - prev) / 1e6; if (g >= 60) since = 0; else { since++; if (since > 3) { shown++; if (g > 12.5) late++ } } }
  { prev = $1 }
  END { printf "on screen: %d of %d animation frames shown a refresh or more late\n", late, shown }'
rm -f "$sf"
log=$(adb logcat -d -s tempo:V | sed 's/^.*tempo *: //')
late=$(grep -c "^late:" <<<"$log" || true)
frames=$(grep -oE "^animation: [0-9]+" <<<"$log" | awk '{ s += $2 } END { print s + 0 }')
echo "scroll: $late late of $frames frames over $n flings"
grep "^late:" <<<"$log" | head -${2:-0} || true
