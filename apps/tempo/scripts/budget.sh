#!/usr/bin/env bash
# Frame work against the 6 ms budget (perf.budget_ns) while in use: flings the Tasks list and switches
# tabs, then reports each frame's CPU work (callback start to the end of the swap) and, where EGL
# frame timestamps exist, its ready time (start to GPU done), from Tempo's per-frame log
# (debug.tempo.late 2, src/pacing.zig): how many frames went over, split by core type, and where the
# time went in the frames that did. Taps assume a 1080x2400 layout.
#   budget.sh [flings=16] [switches=12] [little_cores=0-5]
set -euo pipefail
pkg=io.github.fakelozic.tempo
guard() {
  adb shell dumpsys activity activities | grep -m1 topResumedActivity | grep -q "$pkg/" ||
    { echo "budget: Tempo is not in the foreground; stopping" >&2; exit 1; }
}
if [[ $(adb shell getprop debug.tempo.late | tr -d '\r') != 2 ]]; then
  adb shell setprop debug.tempo.late 2
  adb shell am force-stop $pkg
  adb shell am start -W -n $pkg/android.app.NativeActivity >/dev/null
  sleep 2
fi
guard; adb shell input tap 590 2280; sleep 1   # the Tasks tab
flings=${1:-16}; switches=${2:-12}; little=${3:-0-5}
lo=${little%-*}; hi=${little#*-}
adb logcat -c
for ((i = 0; i < flings; i++)); do
  guard
  if ((i % 2 == 0)); then adb shell input swipe 540 1900 540 900 120; else adb shell input swipe 540 900 540 1900 120; fi
  sleep 0.9
done
for ((i = 0; i < switches; i++)); do
  guard
  if ((i % 2 == 0)); then adb shell input tap 330 2280; else adb shell input tap 590 2280; fi
  sleep 0.8
done
sleep 0.5
adb logcat -d -s tempo:V | sed 's/^.*tempo *: //' | grep "^work:" | awk -v lo="$lo" -v hi="$hi" -v budget=6 '
  {
    w = $2; core = substr($NF, 4) + 0; little = core >= lo && core <= hi
    n++; ws[n] = w; if (w > budget) over++
    if (little) { nl++; if (w > budget) ol++ } else { nb++; if (w > budget) ob++ }
    if (w > worst) worst = w
    if (w > budget) { for (k = 0; k < 3; k++) st[k] += $(4 + k); sw += $9; io += $12 }
    ins += $12
    if ($15 > 0) { nr++; rs[nr] = $15; if ($15 > budget) ro++ }
    for (k = 0; k < 3; k++) all[k] += $(4 + k)
  }
  END {
    if (n == 0) { print "budget: no frames logged"; exit 1 }
    asort(ws)
    printf "frames %d: %d over %d ms (%.1f%%); median %.2f, p95 %.2f, p99 %.2f, worst %.2f ms\n", n, over, budget, 100 * over / n, ws[int(n * 0.5) + 1], ws[int(n * 0.95) + 1], ws[int(n * 0.99) + 1], worst
    printf "  little cores: %d frames, %d over; big cores: %d frames, %d over\n", nl, ol, nb, ob
    if (nr) { asort(rs); printf "  ready (start to GPU done), %d frames: %d over %d ms; median %.2f, p95 %.2f, p99 %.2f, worst %.2f ms\n", nr, ro, budget, rs[int(nr * 0.5) + 1], rs[int(nr * 0.95) + 1], rs[int(nr * 0.99) + 1], rs[nr] }
    printf "  mean per frame:  build %.2f, upload %.2f, draw %.2f ms; %.0f instances\n", all[0] / n, all[1] / n, all[2] / n, ins / n
    if (over) printf "  mean when over:  build %.2f, upload %.2f, draw %.2f ms; swap %.2f; %.0f instances\n", st[0] / over, st[1] / over, st[2] / over, sw / over, io / over
  }'
