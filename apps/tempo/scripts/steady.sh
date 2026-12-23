#!/usr/bin/env bash
# Is Tempo holding the display's full rate? Switches the perf panel's "Hold <max> Hz" on, waits,
# then reports two views of the same seconds, and switches it off again:
#  - SurfaceFlinger's: when each of the last ~127 frames reached the screen (frames shown late);
#  - Tempo's own perf lines (frames whose vsync callback came a vsync or more late).
# Run with Tempo in the foreground  with nothing open. Arg: seconds (10).
set -euo pipefail
guard() {
  adb shell dumpsys activity activities | grep -m1 topResumedActivity | grep -q "io.github.fakelozic.tempo/" ||
    { echo "steady: Tempo is not in the foreground; stopping" >&2; exit 1; }
}
# The frame-time chip and its panel are only there with debug.tempo.perf 1; that needs a restart.
if [[ $(adb shell getprop debug.tempo.perf | tr -d '\r') != 1 ]]; then
  adb shell setprop debug.tempo.perf 1
  adb shell am force-stop io.github.fakelozic.tempo
  adb shell am start -W -n io.github.fakelozic.tempo/android.app.NativeActivity >/dev/null
  sleep 2
fi
layer=$(adb shell dumpsys SurfaceFlinger --list | grep -m1 "^VRI-io.github.fakelozic.tempo/" | tr -d '\r')
guard
adb shell input tap 800 200   # perf chip
sleep 0.8
guard
adb shell input tap 945 331   # Hold <max> Hz
sleep 2
adb logcat -c
adb shell dumpsys SurfaceFlinger --latency-clear "$layer" >/dev/null
sleep "${1:-10}"
adb shell dumpsys SurfaceFlinger --latency "$layer" | tr -d '\r' | awk '
  NR == 1 { period = $1; next }
  NF == 3 && $2 > 0 && $2 < 9e18 { t[n++] = $2 }
  END {
    late = 0; worst = 0
    for (i = 1; i < n; i++) { g = t[i] - t[i-1]; if (g > 1.5 * period) late++; if (g > worst) worst = g }
    printf "SurfaceFlinger: %d frames shown at a %.2f ms refresh, %.1f fps; %d shown a refresh or more late; worst gap %.1f ms\n",
      n, period / 1e6, (n - 1) * 1e9 / (t[n-1] - t[0]), late, worst / 1e6
  }'
adb logcat -d -s tempo:V | grep -A4 "perf (steady)" | tail -5 | sed 's/^.*tempo *: //'
guard
adb shell input tap 945 331
sleep 0.3
guard
adb shell input tap 800 200
