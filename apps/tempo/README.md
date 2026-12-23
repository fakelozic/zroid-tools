# Tempo

Plan your tasks, start a focus session and get reminders even when Tempo is in
the background. On a reminder notification, choose **+15 min** to snooze or
**Done** to complete the task.

Tempo began as an Android rendering experiment in [zui](https://github.com/fakelozic/zui).
The app uses Zig 0.17.1 and OpenGL ES. zui reads the fonts and rasterises
[text and icons](#text) into a shared GPU atlas.

## What it shows

- **Almost all Zig, and no Gradle.** It's a `NativeActivity` app. The soft keyboard, system
  bars, haptics and refresh rate go through JNI. The only other code is one small Kotlin class
  for notifications (see below); R8 keeps the part of Kotlin's library it uses, about 1 KB.
- **Notifications while it's away:** when a session ends and when a reminder comes due. Android
  freezes a backgrounded app within seconds, so when Tempo goes to the background it sets exact
  alarms (`src/notify.zig`). An alarm starts the `Alarm` receiver, which posts the notification.
  When Tempo comes back, it cancels the alarms and clears its notifications.
  - A reminder's notification has the in-app banner's buttons, **+15 min** and **Done**. The
    receiver doesn't touch the SQLite database (two copies of SQLite in one process can corrupt
    it): it writes each press as a line to `files/actions.txt`, which Tempo applies when it comes
    back (`State.applyActions`). +15 min also sets the next alarm straight away.
  - On a locked phone it's only a notification; Tempo doesn't open over the lock screen.
- **A few instanced draw calls per frame** with OpenGL ES 3.2: rounded boxes, shadows, rings and
  text as signed-distance shapes.
- **Three looks:** Light, Dark and Glass. Glass blurs what lies under the bar and behind menus;
  the blur is made small, and again only when what it shows has changed (`src/blur.zig`).
- **Text and icons rasterised in Zig** from TrueType fonts and vector paths, into one atlas.
- **Gestures:** press-hold-slide menus, swipe to complete or delete, drag to reorder, and springs
  for motion.
- **Storage:** SQLite in WAL mode.
- **Frame pacing:** Choreographer vsync. It only draws when something changed or is moving, and
  asks for the display's highest refresh rate. When finished pictures pile up waiting to be shown,
  it leaves one refresh out so touches show at once again (`src/queue.zig`).

## Tested on

| Phone | GPU | Refresh | Steady GPU time per frame |
| --- | --- | --- | --- |
| Moto G52 | Adreno 610 | 90 Hz | 6–9 ms |
| Nothing Phone (2a) | Mali-G610 MC4 | 120 Hz | under 1 ms |

These come from the app's own perf panel. They aren't a controlled benchmark.

## Building

You need:

- Zig 0.17.1;
- the Android SDK, with `platforms;android-37.0`, `build-tools;37.0.0` and `ndk;30.0.16248370`,
  in `~/Android/Sdk` or `$ANDROID_HOME`;
- the Kotlin compiler, for the apps' Android code: `mise install` in the repository gets the
  version `mise.toml` names (or point `KOTLIN_HOME` at another);
- a Java runtime, for `keytool`, `apksigner`, the Kotlin compiler and R8, which shrinks the
  Kotlin to what the app uses.

From the repository root:

```sh
shared/android/apk.sh tempo            # zig-out/tempo.apk, release-safe build
shared/android/apk.sh tempo install    # ... and install it over adb
zig build test-tempo                   # the parts that don't need a phone, run on the PC
```

Tempo's part of the build is [tempo.zig](tempo.zig); the root `build.zig` calls it.

The APK is signed with the standard Android debug key. The script creates the key if it's
missing. The app needs Android 12 (API 31) or later and a 64-bit ARM phone. Its permissions are
`VIBRATE`, `POST_NOTIFICATIONS` (asked for on first start) and exact alarms (`USE_EXACT_ALARM`,
which Android grants to timer apps without asking).

Alarms don't survive a reboot: open Tempo once after restarting the phone.

To check notifications without waiting for a session to end:
`adb shell setprop debug.tempo.notify 8`, then send Tempo to the background. A test reminder
arrives 8 seconds later, with working buttons, for a task that doesn't exist, so pressing them
changes nothing real. Set it back to `0` afterwards.

To read the app's log: `adb logcat -s tempo`.

## Measuring scripts

Each one stops unless Tempo is the app in front, so blind taps never reach another app. The tap
positions are for a 1080×2400 screen.

| Script | What it does |
| --- | --- |
| `scripts/use.py` | goes through everything Tempo does on a made-up list, in one of the three looks, and counts late and held frames. Start here |
| `scripts/hold.sh` | opens the perf panel, holds the top refresh rate for a few seconds, prints the timings |
| `scripts/spin.sh` | redraws a still screen every vsync and prints its steady cost |
| `scripts/measure.sh` | restarts Tempo with a numbered shader experiment and prints the timings |
| `scripts/soak.sh` | taps and swipes through the app and leaves and reopens it, to check memory stays flat (`dumpsys meminfo`) |
| `scripts/steady.sh` | holds the top refresh rate and compares SurfaceFlinger's view of the shown frames with Tempo's |
| `scripts/scroll.sh` | flings the task list and counts late frames, both Tempo's and on screen |
| `scripts/tabs.sh` | switches between the two tabs and counts late frames |
| `scripts/smooth.py` | from a log with `debug.tempo.late 2`: how evenly animation time advanced against the screen's |
| `scripts/budget.sh` | flings and tab switches; each frame's CPU time and ready time against the 6 ms budget, by core type |
| `scripts/bench.sh` | the worst steady case (blur remade every frame) with the frame thread kept to one kind of core |

`scroll.sh` and `tabs.sh` use the late-frame log (`adb shell setprop debug.tempo.late 1`, then
restart Tempo; they do this themselves). Each late frame is logged with what the frame before it
spent its time on; `src/pacing.zig` explains how to read it.

The frame budget is 6 ms (`perf.budget_ns`), for the CPU (everything the frame thread does for a
frame, the swap included) and for the whole frame until the GPU has finished drawing it ("ready",
from EGL frame timestamps). The perf panel shows both against it. Other switches for measuring:
`debug.tempo.nohint 1` turns off the performance hints (`src/hint.zig`), and
`debug.tempo.cores 0-5` keeps the frame thread on those cores.

## Text

`src/text.zig` bakes every style once, when the window first appears, into one R8 texture that the
icons share, and then draws each string as glyph instances in the frame's single draw call.

- **From zui** (`zui.text`, `zui.draw`): reading the TrueType fonts (character map, advances,
  ascender and descender, outlines), GPOS pair kerning, the widest digit for tabular figures,
  UTF-8 decoding (a bad byte is one U+FFFD), and the coverage rasteriser for glyphs and icons.
  Layout follows zui's rules: kerning, letter spacing, tabular digits centred in the widest
  digit's width and never kerned (so the timer keeps one width as it counts), and a "…" kerned
  against the text it ends; when not even "…" fits, nothing is drawn.
- **Tempo's own:** the nine styles, the atlas (glyphs at whole device pixels, four quarter-pixel
  phases for the interface sizes, curves cut finer than zui's default), cap heights, a fixed
  character set (Latin, plus · – — … • × → ’ “ ” °) with "?" for anything else, tracking between
  letters only, and no space before a "…".
- **Fast:** zui's own `text.measure` reads the font tables for every character. Tempo reads them
  once, through zui, into tables per face (glyph, advance and kerning for each pair of its
  characters) and lays text out from those. Tests check the widths, positions and cuts against
  `zui.text.measure`, `zui.text.Pen` and `zui.text.fit`, bit for bit.

## Layout

| File | What it is |
| --- | --- |
| `src/main.zig` | Android's callbacks, handed to the app's thread |
| `src/app.zig` | the app's thread: looper, touch, keys, vsync |
| `src/ui.zig` | the Focus and Tasks screens, immediate mode |
| `src/gpu.zig` | EGL and OpenGL ES 3.2: one buffer of shapes, drawn in order |
| `src/shaders.zig` | the shaders |
| `src/blur.zig` | the Glass look's lit room and its blurred views of the page |
| `src/queue.zig` | notices finished pictures waiting to be shown, and lets them drain |
| `src/text.zig` | the text atlas, measuring, cutting with "…" and drawing, on zui's fonts |
| `src/icons.zig` | vector icons, rasterised into the atlas at startup |
| `src/theme.zig`, `src/color.zig` | the three themes (Light, Dark, Glass) and OKLab colour mixing |
| `src/motion.zig` | springs, rubber-band scrolling and velocity tracking |
| `src/intent.zig` | gesture state machines and reminder times |
| `src/editor.zig` | the soft keyboard, through a hidden Android `EditText` |
| `src/jni.zig` | JNI calls: insets, system bars, haptics, refresh rate |
| `src/notify.zig` | notification channels and permission, and the alarms set while Tempo is away |
| `android/kotlin/.../Alarm.kt` | the receiver: posts a notification when an alarm goes off, and handles its buttons |
| `src/state.zig`, `src/db.zig` | what Tempo remembers, saved in SQLite |
| `src/perf.zig` | per-frame CPU and GPU timing, and the 6 ms frame budget |
| `src/hint.zig` | tells Android the frame budget and how long each frame took (performance hints) |
| `src/pacing.zig` | the opt-in log of late frames and why they were late (`debug.tempo.late`) |
| `src/vsync.zig` | the time each frame's animations show: when Android expects the frame on screen |
| `src/haptics.zig` | vibrations, on a thread of their own so they never hold up a frame |
| `src/sync.zig`, `src/log.zig` | a small futex mutex, and logging to logcat |
| `src/pure_tests.zig` | the tests that run on the PC |
| `tempo.zig` | Tempo's part of the repo build |

## Third-party code

- zui (<https://github.com/fakelozic/zui>, MIT), at the commit the repo's `build.zig.zon` names:
  its font reader, and its rasteriser, a Zig port of font-rs under the Apache License 2.0 (the
  notice is in zui's `src/draw/raster.zig`; the full text is in [THIRD_PARTY.md](../../THIRD_PARTY.md)).
- `third_party/sqlite3.c`, `sqlite3.h`: the SQLite 3.55.0 amalgamation, in the public domain.
- `src/fonts/Inter-*.ttf`, `InterDisplay-Light.ttf`: Inter, under the SIL Open Font License
  (`src/fonts/LICENSE-Inter.txt`).

Everything else is under the repository's [MIT license](../../LICENSE).
