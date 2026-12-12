# still

A fast photo camera for Android that keeps pictures the way the sensor saw them: no noise
smoothing, no sharpening, no multi-frame tricks. Written in Zig as a `NativeActivity`: no Java
or Kotlin of its own, and no Gradle. Its text and threads come from
[zui](https://github.com/fakelozic/zui); the camera, the GPU drawing and the Android glue are its
own until zui has an Android layer.

## What it does

- **Fast.** The live picture comes straight from the camera's buffers to the GPU. The shutter
  fires as your finger lands, and the volume keys work as a shutter too.
- **Self-timer.** Tap the stopwatch at the top right to cycle through **3s**, **10s** and **off**.
  Start with the shutter or a volume key. The number counts down over the live picture.
  Tap the stop square, press a volume key again or press Back to cancel. Switching cameras,
  changing RAW or opening the gallery also cancels the shot. Leaving the app resets the timer
  to off.
- **No processing.** Noise reduction and edge sharpening are off for photos, and each photo is a
  single exposure. JPEGs are saved at quality 98 to `DCIM/still`.
- **Low light.** In Auto on the Phone (2a) rear camera, Still can halve high ISO and double
  exposure time up to about 1/50 s when focus is confirmed and the scene has been steady
  for at least 300 ms. The shutter never waits for this. Moving subjects can blur, so choose
  a faster shutter for action. Manual controls, exposure lock and RAW bypass this adjustment.
- **Focus.**
  - Tap to focus and set exposure there. Tap the ring again to go back to automatic.
  - Hold to lock focus and exposure (AE/AF lock).
  - FOCUS → manual focus dial, with focus peaking (sharp edges glow green) and a zoomed loupe.
- **Pro controls** in the row under the picture: ISO, shutter, focus, white balance, EV.
  - Tap a control to open its dial, drag to change it, and tap **A** to set it back to automatic.
  - Set only ISO or only shutter and the app meters the other one itself.
  - With both set, METER shows how far off a normal exposure the picture is.
- **Grid and level**, toggled from the top-left buttons. The viewfinder keeps the full 4:3
  picture on shorter screens, with the controls below it.
- **RAW.** The RAW button beside the timer saves a DNG beside each JPEG.
  - It's the sensor's own data, with the camera's colour calibration, lens-shading gain maps and
    noise profile in the file.
  - Raw editors develop it: Lightroom, darktable, RawTherapee, Snapseed.
- **Front and back camera**, using the button right of the shutter. The front camera's live
  picture is mirrored; saved photos aren't.
- **Its own gallery**, from the button left of the shutter. It shows only photos still took,
  newest first.
  - Swipe between photos, pinch to zoom, or double-tap to zoom to 100% and check focus.
  - Pull a photo down or press Back to close it.
  - **Share**, **Info** (the photo's settings) and **Delete** (moves it to the system trash, with
    UNDO; its DNG goes along).

The app asks for the camera permission only. It needs no storage permission, because Android
lets an app manage the photos it saved itself.

## Building

From the repository's root, with what [the root README](../../README.md#building) lists:

```sh
shared/android/apk.sh still            # zig-out/still.apk, release-safe build
shared/android/apk.sh still install    # ... and install it over adb
OPTIMIZE=fast shared/android/apk.sh still
zig build test-still                   # host tests for DNG, text, layout and the self-timer
```

The APK is signed with the standard Android debug key, which the script creates if missing. The
app needs Android 12 (API 31) or later, and a camera that supports manual sensor control for the
pro controls.

To read the app's log: `adb logcat -s still`

## Layout

| File | What it is |
| --- | --- |
| `src/main.zig` | Android's callbacks, handed to the app's thread |
| `src/app.zig` | the app's thread: events, touch, drawing, the camera screen |
| `src/layout.zig` | viewfinder, magnifier and touch geometry, including system bar and cutout insets |
| `src/shutter.zig` | self-timer, cancellation and looper deadlines |
| `src/low_light.zig` | Motion check and low-light exposure selection |
| `src/camera.zig` | Camera2 (NDK): live picture, photos, RAW, controls |
| `src/controls.zig` | the pro controls' stops, dials and buttons |
| `src/focus.zig` | the focus ring and the manual focus dial |
| `src/overlay.zig` | grid, level, icons |
| `src/gpu.zig` | EGL / OpenGL ES 3 drawing |
| `src/text.zig` | text: zui lays it out; one texture per size, made when the size is first drawn |
| `src/text_bake.zig` | each size's letters, rasterised by zui and packed into one bitmap (tested on the PC) |
| `src/fonts/` | Inter SemiBold, subset to the letters still writes (18 KB), and its licence |
| `src/store.zig` | saving JPEG and DNG through MediaStore |
| `src/dng.zig` | the DNG writer |
| `src/library.zig` | listing, decoding, sharing and trashing the app's photos |
| `src/gallery.zig` | the gallery's grid and viewer |
| `src/settings.zig` | the few things remembered between runs |
| `src/jni.zig` | calls into Android's Java side |
| `src/pure_tests.zig` | the tests that need no Android |
| `still.zig` | still's part of the repo build: `libstill.so`, linked against the NDK and zui |

Status and what's next: [docs/PLAN.md](docs/PLAN.md).
