#!/usr/bin/python3
"""How evenly animation time advanced: reads Tempo's `frame: <vsync> <sample>` lines
(debug.tempo.late=2) from logcat text on stdin. Within an animation (frames < 60 ms apart), the
time between two frames' sample times should be a whole number of refresh periods; this prints
how far each step was from that, in ms, and how often the step and the vsync step disagree
(the animation moved more or less than the screen did)."""
import re, sys, statistics

frames = [(int(a), int(b)) for a, b in re.findall(r"frame: (\d+) (\d+)", sys.stdin.read())]
period = float(sys.argv[1]) * 1e6 if len(sys.argv) > 1 else 1e9 / 120
errs, mismatch, steps = [], 0, 0
for (v0, s0), (v1, s1) in zip(frames, frames[1:]):
    dv, ds = v1 - v0, s1 - s0
    if dv <= 0 or dv > 60e6:
        continue
    steps += 1
    # The screen moved on by round(dv / period) refreshes; the animation by ds.
    err = ds - round(dv / period) * period
    errs.append(err / 1e6)
    if abs(err) > 0.25e6:
        mismatch += 1
if not errs:
    sys.exit("no frame: lines")
errs_abs = sorted(abs(e) for e in errs)
print(f"{steps} steps: animation time off the screen's by median {statistics.median(errs_abs):.3f} ms, "
      f"p99 {errs_abs[int(len(errs_abs) * 0.99)]:.3f} ms, worst {errs_abs[-1]:.3f} ms; "
      f"{mismatch} steps off by more than 0.25 ms")
