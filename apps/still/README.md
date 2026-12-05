# still

A fast photo camera for Android that keeps pictures the way the sensor saw them: no noise
smoothing, no sharpening, no multi-frame tricks. Written in Zig as a `NativeActivity`: no Java
or Kotlin of its own, and no Gradle.

## What it does

- **Fast.** The live picture comes straight from the camera's buffers to the GPU. The shutter
  fires as your finger lands, and the volume keys work as a shutter too.
- **No processing.** Noise reduction and edge sharpening are off for photos, and each photo is a
  single exposure. JPEGs are saved at quality 95 to `DCIM/still`.
- **Focus.**
  - Tap to focus and set exposure there. Tap the ring again to go back to automatic.
  - Hold to lock focus and exposure (AE/AF lock).
  - FOCUS → manual focus dial, with focus peaking (sharp edges glow green) and a zoomed loupe.
- **Pro controls** in the row under the picture: ISO, shutter, focus, white balance, EV.
  - Tap a control to open its dial, drag to change it, and tap **A** to set it back to automatic.
  - Set only ISO or only shutter and the app meters the other one itself.
  - With both set, METER shows how far off a normal exposure the picture is.
- **Grid and level**, toggled from the top-left buttons.
- **RAW.** The RAW button (top left) saves a DNG beside each JPEG.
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

You need:

- Zig 0.17
- the Android SDK: `platforms;android-37.0`, `build-tools;37.0.0` and `ndk;30.0.16248370`, in
  `~/Android/Sdk` or `$ANDROID_HOME`
- a JDK, for `keytool` and `apksigner`

```sh
scripts/apk.sh            # zig-out/still.apk, release-safe build
scripts/apk.sh install    # ... and install it over adb
OPTIMIZE=fast scripts/apk.sh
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
| `src/camera.zig` | Camera2 (NDK): live picture, photos, RAW, controls |
| `src/controls.zig` | the pro controls' stops, dials and buttons |
| `src/focus.zig` | the focus ring and the manual focus dial |
| `src/overlay.zig` | grid, level, icons |
| `src/gpu.zig` | EGL / OpenGL ES 3 drawing |
| `src/text.zig` | text, rendered by Android once into a texture atlas |
| `src/store.zig` | saving JPEG and DNG through MediaStore |
| `src/dng.zig` | the DNG writer |
| `src/library.zig` | listing, decoding, sharing and trashing the app's photos |
| `src/gallery.zig` | the gallery's grid and viewer |
| `src/settings.zig` | the few things remembered between runs |
| `src/jni.zig` | calls into Android's Java side |

Status and what's next: [docs/PLAN.md](docs/PLAN.md).
