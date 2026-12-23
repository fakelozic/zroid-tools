#!/usr/bin/env python3
"""Frame pacing across everything Tempo does: tabs, scrolling, menus, the add sheet, the dial,
themes, and taps after a rest. For each scene, two views of the same seconds:

  shown   when each frame reached the screen (SurfaceFlinger's present times): frames, and how
          many refreshes kept the old picture while something was moving ("held")
  late    Tempo's own count (src/pacing.zig): callbacks that came a vsync or more late, and the
          CPU, swap and ready times per frame

  use.py [--theme 1|2|3] [--scenes tabs,scroll,...] [--save FILE] [--no-restart]

Runs on the made-up list (`debug.tempo.demo`), which is never saved, so the real reminders are
not touched. Stops as soon as Tempo isn't in front. Tap positions are for a 1084x2412 screen."""
import argparse, json, re, subprocess, sys, time

PKG = "io.github.fakelozic.tempo"


def sh(cmd):
    return subprocess.run(["adb", "shell", cmd], capture_output=True, text=True).stdout.replace("\r", "")


def guard():
    if PKG + "/" not in sh("dumpsys activity activities | grep -m1 topResumedActivity"):
        sys.exit("use: Tempo is not in front; stopping")


FOCUS, TASKS, ADD = "input tap 330 2280", "input tap 590 2280", "input tap 850 2280"
UP, DOWN = "input swipe 540 1900 540 900 120", "input swipe 540 900 540 1900 120"
# name: (before, the scene, how often, after)
SCENES = {
    "tabs": (FOCUS, f"{TASKS}; sleep 0.8; {FOCUS}; sleep 0.8", 5, ""),
    "scroll": (TASKS, f"{UP}; sleep 0.7; {UP}; sleep 0.7; {DOWN}; sleep 0.7; {DOWN}; sleep 0.7", 3, ""),
    "drag": (TASKS, "input swipe 540 1800 540 900 900; sleep 0.2; input swipe 540 900 540 1800 900; sleep 0.2", 3, ""),
    "menu": (TASKS, "input swipe 500 1000 500 1000 450; sleep 0.6; input keyevent BACK; sleep 0.6", 5, ""),
    "sheet": (TASKS, f"{ADD}; sleep 0.9; input keyevent BACK; sleep 0.4; input keyevent BACK; sleep 0.6", 4, ""),
    "dial": (FOCUS, "input swipe 804 842 542 1110 700; sleep 0.3; input swipe 542 1110 804 842 700; sleep 0.3", 4, ""),
    "theme": (FOCUS, "input tap 986 196; sleep 0.9", 6, ""),
    "rested": (FOCUS, f"sleep 2.2; {TASKS}; sleep 2.2; {FOCUS}", 3, "sleep 0.8"),
}


def quant(values, p):
    values = sorted(values)
    return values[min(len(values) - 1, int(len(values) * p))] if values else 0.0


def run(name):
    before, body, times, after = SCENES[name]
    guard()
    layer = next(l for l in sh("dumpsys SurfaceFlinger --list").splitlines() if l.startswith(f"VRI-{PKG}/"))
    sh(f"{before}; sleep 1; logcat -c")
    # The compositor keeps the last 128 frames, about a second, so it is asked all along.
    out = sh(f"(while :; do dumpsys SurfaceFlinger --latency '{layer}'; sleep 0.35; done) & S=$!; "
             f"for i in $(seq {times}); do {body}; done; {after or 'true'}; sleep 0.5; kill $S; echo =LOG=; logcat -d -s tempo:V")
    guard()
    stats, _, log = out.partition("=LOG=")
    present = sorted({int(f[1]) for f in (l.split() for l in stats.splitlines()) if len(f) == 3 and 0 < int(f[1]) < 9e18})
    # Asked for by a running animation: Tempo's frames say so by coming back to back, so a gap
    # of a few refreshes inside a run is a held picture; a longer one is Tempo at rest.
    gaps = [(b - a) / 1e6 for a, b in zip(present, present[1:])]
    held, since = 0, 0
    for g in gaps:
        if g >= 60:
            since = 0
            continue
        since += 1
        if since > 1 and g > 12.5:
            held += round(g / (1000 / 120)) - 1
    work, swap, ready = [], [], []
    for m in re.finditer(r"work: ([\d.]+) \|.*?\| swap ([\d.]+) \|.*?ready ([\d.]+)", log):
        work.append(float(m[1]))
        swap.append(float(m[2]))
        if float(m[3]) > 0:
            ready.append(float(m[3]))
    late = len(re.findall(r"tempo\s*: late:", log))
    row = dict(scene=name, shown=len(present), held=held, frames=len(work), late=late,
               work50=quant(work, .5), work99=quant(work, .99), worst=max(work, default=0), swap99=quant(swap, .99),
               ready50=quant(ready, .5), ready99=quant(ready, .99), ready_max=max(ready, default=0))
    return row, [l for l in log.splitlines() if " late:" in l]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--theme", default="3", choices="123")
    ap.add_argument("--scenes", default=",".join(SCENES))
    ap.add_argument("--save")
    ap.add_argument("--no-restart", action="store_true")
    ap.add_argument("--lates", type=int, default=0, help="print this many of Tempo's late lines per scene")
    a = ap.parse_args()
    if not a.no_restart:
        sh(f"setprop debug.tempo.demo {a.theme}; setprop debug.tempo.late 2; am force-stop {PKG}; "
           f"am start -W -n {PKG}/android.app.NativeActivity; sleep 1.5")
    rows = []
    print(f"{'scene':8} {'shown':>6} {'held':>5} | {'frames':>6} {'late':>4} | work p50/p99/max   swap p99 | ready p50/p99/max")
    for name in a.scenes.split(","):
        r, lates = run(name)
        rows.append(r)
        print(f"{name:8} {r['shown']:6} {r['held']:5} | {r['frames']:6} {r['late']:4} | "
              f"{r['work50']:4.1f} {r['work99']:5.1f} {r['worst']:5.1f}   {r['swap99']:8.1f} | {r['ready50']:5.1f} {r['ready99']:5.1f} {r['ready_max']:5.1f}", flush=True)
        for l in lates[:a.lates]:
            print("     " + l.split("late:", 1)[1].strip())
    tot = {k: sum(r[k] for r in rows) for k in ("shown", "held", "frames", "late")}
    print(f"{'all':8} {tot['shown']:6} {tot['held']:5} | {tot['frames']:6} {tot['late']:4}")
    if a.save:
        json.dump(rows, open(a.save, "w"), indent=1)


main()
