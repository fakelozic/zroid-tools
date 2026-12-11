#!/usr/bin/env bash
# Frame pacing across screen changes: switches between the Focus and Tasks tabs N times (default
# 10) and reports Tempo's late frames (src/pacing.zig, debug.tempo.late). Ends on the Tasks tab.
set -euo pipefail
guard() {
  adb shell dumpsys activity activities | grep -m1 topResumedActivity | grep -q "io.github.fakelozic.tempo/" ||
    { echo "tabs: Tempo is not in the foreground; stopping" >&2; exit 1; }
}
# Needs Tempo's late-frame log (src/pacing.zig); switching it on restarts Tempo.
if [[ ! $(adb shell getprop debug.tempo.late | tr -d '\r') =~ ^[12]$ ]]; then
  adb shell setprop debug.tempo.late 1
  adb shell am force-stop io.github.fakelozic.tempo
  adb shell am start -W -n io.github.fakelozic.tempo/android.app.NativeActivity >/dev/null
  sleep 2
  guard; adb shell input tap 590 2280; sleep 1   # the Tasks tab
fi
n=${1:-10}
adb logcat -c
for ((i = 0; i < n; i++)); do
  guard; adb shell input tap 330 2280; sleep 1.2   # Focus
  guard; adb shell input tap 590 2280; sleep 1.2   # Tasks
done
log=$(adb logcat -d -s tempo:V | sed 's/^.*tempo *: //')
late=$(grep -c "^late:" <<<"$log" || true)
frames=$(grep -oE "^animation: [0-9]+" <<<"$log" | awk '{ s += $2 } END { print s + 0 }')
echo "tabs: $late late of $frames frames over $((2 * n)) switches"
