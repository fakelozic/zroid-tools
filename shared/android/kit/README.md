# The kit

What zroid-tools' apps share to run as a `NativeActivity` drawn from Zig: Tempo's engine
(apps/tempo/src), taken out of Tempo so a new app is only its own screens.

| File | What it does |
| --- | --- |
| `kit.zig` | the module's root: what an app imports as `kit` |
| `glue.zig` | Android's main thread ↔ the app's own thread; window, input, frames, lifecycle |
| `gpu.zig` | EGL and GLES 3.2: one instanced draw call in one pass (Tempo's renderer, no glass) |
| `text.zig` | fonts and icons baked into one R8 atlas at start; the app picks faces, styles, icons |
| `pen.zig` | drawing an app's vector icons on a 24 × 24 grid |
| `material.zig` | the system's Material You palettes (Android 12+) and Material 3's colour roles |
| `motion.zig` | springs, decay, a scroller |
| `hint.zig` | performance hints: a 6 ms frame budget, timed to GPU done where Android can |
| `haptics.zig`, `jni.zig` | vibration on its own thread; JNI helpers (status bar, insets, clipboard) |
| `vsync.zig` | frame timelines: animations for when the frame reaches the screen |
| `log.zig`, `sync.zig`, `color.zig`, `font.zig`, `raster.zig` | logcat, thread handoff, OKLab colour, TrueType, coverage |

An app's `main.zig`:

```zig
const kit = @import("kit");
const App = @import("app.zig").App;

pub const std_options = kit.std_options;
pub const panic = kit.panic;

export fn ANativeActivity_onCreate(activity: [*c]kit.c.ANativeActivity, saved: ?*anyopaque, saved_size: usize) void {
    _ = saved;
    _ = saved_size;
    kit.glue.onCreate(App, activity);
}
```

`App` is a struct with defaults for every field (the kit makes it with `.{}`) and these
declarations; glue.zig has the details.

- `pub const Text = kit.Text(Cfg)`: the app's fonts, text styles and icons (text.zig).
- `init(app, k)`, `layout(app, k)`, `draw(app, k, batch, text, now) bool` (true: draw the next
  frame too), `touch(app, k, event)`.
- Optional: `back`, `resumed`, `paused`, `mainResume` (on Android's main thread, to ask for a
  permission), `wakeNs` (a frame wanted later).

`k: *kit.Kit` is the platform: the window's size and safe area in pixels, pixels per dp,
`dark` (the system's theme), `tones` (its Material You colours), the private files directory,
`feel(haptic)`, `keepScreenOn(on)`, and the JNI env for anything else.

The log tag and the `debug.<app>.nohint` property are the app's name (shared/android/app.zig
passes it in). `adb logcat -s <app>` shows what the kit logs.
