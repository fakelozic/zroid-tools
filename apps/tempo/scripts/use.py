#!/usr/bin/env python3
"""Frame pacing across everything Tempo does: tabs, scrolling, menus, the add sheet, the dial,
themes, and taps after a rest. For each scene, two views of the same seconds:

  shown   when each frame reached the screen (SurfaceFlinger's present times): frames, and how
          many refreshes kept the old picture though Tempo had drawn a new one ("held"), and
          how many frames came a refresh or more after the one they were made for ("behind":
          finished pictures waiting in Android's queue, so touches show later)
  late    Tempo's own count (src/pacing.zig): callbacks that came a vsync or more late, and the
          CPU, swap and ready times per frame

  use.py [--theme 1|2|3] [--scenes tabs,scroll,...] [--save FILE] [--times N] [--no-restart]

Runs on the made-up list (`debug.tempo.demo`), which is never saved, so the real reminders are
not touched. Stops as soon as Tempo isn't in front. Tap positions are for a 1084x2412 screen."""
import argparse, bisect, json, re, subprocess, sys, time

PKG = "io.github.fakelozic.tempo"


def sh(cmd):
    return subprocess.run(["adb", "shell", cmd], capture_output=True, text=True).stdout.replace("\r", "")


def guard():
    if PKG + "/" not in sh("dumpsys activity activities | grep -m1 topResumedActivity"):
        sys.exit("use: Tempo is not in front; stopping")


FOCUS, TASKS, ADD = "input tap 180 2290", "input tap 540 2290", "input tap 900 2290"
UP, DOWN = "input swipe 540 1900 540 900 120", "input swipe 540 900 540 1900 120"
# name: (before, the scene, how often, after)
SCENES = {
    "tabs": (FOCUS, f"{TASKS}; sleep 0.8; {FOCUS}; sleep 0.8", 5, ""),
    "scroll": (TASKS, f"{UP}; sleep 0.7; {UP}; sleep 0.7; {DOWN}; sleep 0.7; {DOWN}; sleep 0.7", 3, ""),
    "drag": (TASKS, "input swipe 540 1800 540 900 900; sleep 0.2; input swipe 540 900 540 1800 900; sleep 0.2", 3, ""),
    "menu": (TASKS, "input tap 500 1000; sleep 0.6; input keyevent BACK; sleep 0.6", 5, ""),
    "sheet": (TASKS, f"{ADD}; sleep 0.9; input keyevent BACK; sleep 0.4; input keyevent BACK; sleep 0.6", 4, ""),
    "dial": (FOCUS, "input swipe 725 1243 907 928 700; sleep 0.3; input swipe 907 928 725 1243 700; sleep 0.3", 4, ""),
    "theme": (FOCUS, "input tap 1010 196; sleep 0.9", 6, ""),
    "rested": (FOCUS, f"sleep 2.2; {TASKS}; sleep 2.2; {FOCUS}", 3, "sleep 0.8"),
}


def quant(values, p):
    values = sorted(values)
    return values[min(len(values) - 1, int(len(values) * p))] if values else 0.0


def present_expected(stats):
    return stats.count("\n") > 40


def run(name, more, again=True):
    before, body, times, after = SCENES[name]
    times = max(1, round(times * more))
    guard()
    layer = next(l for l in sh("dumpsys SurfaceFlinger --list").splitlines() if l.startswith(f"VRI-{PKG}/"))
    sh(f"{before}; sleep 1; logcat -c")
    # The compositor keeps the last 128 frames, about a second, so it is asked all along.
    out = sh(f"(while :; do dumpsys SurfaceFlinger --latency '{layer}'; sleep 0.35; done) & S=$!; "
             f"for i in $(seq {times}); do {body}; done; {after or 'true'}; sleep 0.5; kill $S; echo =LOG=; logcat -d -s tempo:V")
    guard()
    stats, _, log = out.partition("=LOG=")
    if present_expected(stats) and " work: " not in log:
        # Now and then logcat gives back nothing; zeros would read as a perfect score.
        if again:
            return run(name, more, False)
        sys.exit(f"use: no log from Tempo for {name}")
    present = sorted({int(f[1]) for f in (l.split() for l in stats.splitlines()) if len(f) == 3 and 0 < int(f[1]) < 9e18})
    # Each frame says when it should be on screen. In a gap between two pictures, every refresh a
    # frame was due at is a held one; with none due, Tempo was at rest (or a finger was still).
    due = sorted(int(m[1]) for m in re.finditer(r"frame: \d+ (\d+)", log))
    holes = [(a, b, d) for a, b in zip(present, present[1:]) if 12.5e6 < b - a < 60e6
             for d in due[bisect.bisect(due, a + 4e6):bisect.bisect(due, b - 4e6)]]
    held = len(holes)
    drained = len(re.findall(r"queue: one refresh left out", log))
    # Every frame is shown, in order, so the two lists match up from their ends.
    behind = sum(1 for p, d in zip(reversed(present), reversed(due)) if p - d > 5e6)
    work, swap, ready = [], [], []
    for m in re.finditer(r"work: ([\d.]+) \|.*?\| swap ([\d.]+) \|.*?ready ([\d.]+)", log):
        work.append(float(m[1]))
        swap.append(float(m[2]))
        if float(m[3]) > 0:
            ready.append(float(m[3]))
    late = len(re.findall(r"tempo\s*: late:", log))
    row = dict(scene=name, shown=len(present), held=held, behind=behind, frames=len(work), late=late,
               work50=quant(work, .5), work99=quant(work, .99), worst=max(work, default=0), swap99=quant(swap, .99),
               ready50=quant(ready, .5), ready99=quant(ready, .99), ready_max=max(ready, default=0))
    started = lambda t: next((i for i, d in enumerate(reversed([x for x in due if x < t])) if t - d > (i + 1.5) * 8.34e6), 99)
    lines = [f"held: gap {(b - a) / 1e6:.1f} ms, frame due {(d - a) / 1e6:+.1f} into it, {started(d)} frames after a rest" for a, b, d in holes]
    if drained:
        lines.append(f"the queue was drained {drained} times")
    return row, lines + [l.split("late:", 1)[1].strip() for l in log.splitlines() if " late:" in l]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--theme", default="3", choices="123")
    ap.add_argument("--scenes", default=",".join(SCENES))
    ap.add_argument("--save")
    ap.add_argument("--times", type=float, default=0.5, help="1 is about two minutes, the default half that")
    ap.add_argument("--no-restart", action="store_true")
    ap.add_argument("--lates", type=int, default=0, help="explain this many held and late frames per scene")
    a = ap.parse_args()
    if not a.no_restart:
        sh(f"setprop debug.tempo.demo {a.theme}; setprop debug.tempo.late 2; am force-stop {PKG}; "
           f"am start -W -n {PKG}/android.app.NativeActivity; sleep 1.5")
    rows = []
    print(f"{'scene':8} {'shown':>6} {'held':>5} {'behind':>6} | {'frames':>6} {'late':>4} | work p50/p99/max   swap p99 | ready p50/p99/max")
    for name in a.scenes.split(","):
        r, lates = run(name, a.times)
        rows.append(r)
        print(f"{name:8} {r['shown']:6} {r['held']:5} {r['behind']:6} | {r['frames']:6} {r['late']:4} | "
              f"{r['work50']:4.1f} {r['work99']:5.1f} {r['worst']:5.1f}   {r['swap99']:8.1f} | {r['ready50']:5.1f} {r['ready99']:5.1f} {r['ready_max']:5.1f}", flush=True)
        for l in lates[:a.lates]:
            print("     " + l)
    tot = {k: sum(r[k] for r in rows) for k in ("shown", "held", "behind", "frames", "late")}
    print(f"{'all':8} {tot['shown']:6} {tot['held']:5} {tot['behind']:6} | {tot['frames']:6} {tot['late']:4}")
    if a.save:
        json.dump(rows, open(a.save, "w"), indent=1)


main()
