#!/usr/bin/env bash
# Steady worst-case frame cost: Tempo redraws every vsync (debug.tempo.spin) and remakes its frosted
# blur every frame (debug.tempo.exp 17), with the frame thread kept to one kind of core
# (debug.tempo.cores), on the Tasks tab with the list still. Reports CPU work per frame against the
# 6 ms budget. Puts the properties back afterwards.
#   bench.sh [cores=0-5] [seconds=6] [tab=tasks|focus]
set -euo pipefail
pkg=io.github.fakelozic.tempo
cores=${1:-0-5}; secs=${2:-6}; tab=${3:-tasks}
restart() {
  adb shell am force-stop $pkg
  adb shell am start -W -n $pkg/android.app.NativeActivity >/dev/null
  sleep 2
}
cleanup() {
  adb shell setprop debug.tempo.spin 0; adb shell setprop debug.tempo.exp 0
  adb shell setprop debug.tempo.cores "''"; adb shell setprop debug.tempo.late 0
  restart
}
trap cleanup EXIT
adb shell setprop debug.tempo.spin 1; adb shell setprop debug.tempo.exp 17
adb shell setprop debug.tempo.cores "$cores"; adb shell setprop debug.tempo.late 2
restart
if [[ $tab == tasks ]]; then adb shell input tap 590 2280; else adb shell input tap 330 2280; fi
sleep 1.5
adb logcat -c
sleep "$secs"
log=$(adb logcat -d -s tempo:V | sed 's/^.*tempo *: //')
grep "^work:" <<<"$log" | awk -v budget=6 -v cores="$cores" '
  { w = $2; n++; ws[n] = w; if (w > budget) over++; for (k = 0; k < 6; k++) st[k] += $(4 + k); sw += $12; pa += $15; ins += $18 }
  END {
    asort(ws)
    printf "cores %s, %d frames: %d over %d ms; median %.2f, p95 %.2f, worst %.2f ms\n", cores, n, over, budget, ws[int(n * 0.5) + 1], ws[int(n * 0.95) + 1], ws[n]
    printf "  mean: build %.2f, upload %.2f, blur %.2f, clear %.2f, backdrop %.2f, draws %.2f; swap %.2f ms; %.1f passes, %.0f instances\n", st[0] / n, st[1] / n, st[2] / n, st[3] / n, st[4] / n, st[5] / n, sw / n, pa / n, ins / n
  }'
