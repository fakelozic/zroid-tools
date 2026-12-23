# <img src="docs/icon.png" width="64" height="64" align="middle" alt=""> still

still is an Android camera that requests minimal processing. It asks the camera
to skip noise reduction and sharpening and avoids combining multiple exposures.

The app uses Zig and Android's `NativeActivity`, with no app-specific Java or Kotlin
and no Gradle. It uses [zui](https://github.com/fakelozic/zui) for text and thread
coordination and handles camera access, GPU rendering and Android integration itself.

## What it does

- **Fast.** The live picture comes straight from the camera's buffers to the GPU. The shutter
  fires as your finger lands, and the volume keys work as a shutter too.
- **Self-timer.** Tap the stopwatch at the top right to cycle through **3s**, **10s** and **off**.
  Start with the shutter or a volume key. The number counts down over the live picture.
  Tap the stop square, press a volume key again or press Back to cancel. Switching cameras,
  changing RAW or opening the gallery also cancels the shot. Leaving the app resets the timer
  to off.
- **Flash and light.** The bolt in the middle of the top bar goes through what the open camera
  really has. It starts **off**, and is off again after you switch cameras or leave the app.

  | | Back camera | Front camera without a lamp |
  | --- | --- | --- |
  | **AUTO** | the flash fires when the camera finds the scene too dark | – |
  | **ON** | the flash fires with every photo | the screen turns white for the photo |
  | **TORCH** / **LIGHT** | the lamp stays on while you frame | a bright white border round a smaller picture |

  [How it works](#flash-and-light) has the details.
- **No processing.** Noise reduction and edge sharpening are off for photos, and each photo is a
  single exposure. JPEGs are saved at quality 98 to `DCIM/still`.
- **Low light.** In Auto on the Phone (2a) rear camera, Still can halve high ISO and double
  exposure time up to about 1/50 s when focus is confirmed and the scene has been steady
  for at least 300 ms. The shutter never waits for this. Moving subjects can blur, so choose
  a faster shutter for action. Manual controls, exposure lock and RAW bypass this adjustment.
- **Focus.**
  - Tap to focus and set exposure there. Tap the ring again to go back to automatic. The lens goes
    first and the exposure follows (doing both at once holds the lens back for up to a second),
    unless the point is close to white or black.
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
  picture is mirrored. A flip hides the camera's own wait (about 0.4 s on
  the Phone (2a)): the picture blurs at once, the camera changes under the blur, and the new
  camera's first frame takes over and sharpens. About 0.85 s from tap to a sharp picture.
  Turning RAW on or off does the same, since it reopens the camera.
- **Mirrored selfies.** With the front camera on, a mirror button sits between the light and RAW.
  - On: selfies are saved as the screen shows them, flipped left to right. Off (the default):
    they're saved as others see you.
  - The flip is a change to the photo's EXIF orientation tag, so it costs no time and no
    quality. Gallery apps show it flipped. A DNG taken with it gets the same flip.
  - The choice is remembered. Screens under 350 dp wide have no room for the button.
- **Its own gallery**, from the button left of the shutter. It shows only photos still took,
  newest first.
  - Swipe between photos, pinch to zoom, or double-tap to zoom to 100% and check focus.
  - Pull a photo down or press Back to close it.
  - **Share**, **Info** (the photo's settings) and **Delete** (moves it to the system trash, with
    UNDO; its DNG goes along).

The app asks for the camera permission only. It needs no storage permission, because Android
lets an app manage the photos it saved itself.

## Flash and light

**What a press does.** With the light off, or with the torch or the white border already on, the
photo is taken at once, as always. A flash has to be metered first:

- **Back camera, AUTO and ON:** the camera focuses and holds, fires a short pre-flash to meter by,
  then the flash with the photo. Expect up to about a second. In AUTO, a scene that is bright
  enough skips all of it.
- **Front camera, ON:** the whole screen turns white at full brightness. At least 0.4 s later, once
  exposure and colour have settled in that light, the photo is taken. The screen stays white until
  the exposure ends.

The waits are bounded: after 2.5 s for a flash, or 2 s for the screen, the photo is taken with what
there is. One press takes one photo, however often you press meanwhile. With the self-timer, the
metering starts when the countdown ends. **Back** calls a waiting photo off. So does the bolt where it
shows, which also switches the light off.

**With settings made by hand:**

- ISO *and* shutter set: they're kept exactly, and the flash fires at its fixed power at once. Too
  bright or too dark is then yours to correct.
- Only one of them set: the torch comes on for the photo, so the app can meter the other one in
  its light. AUTO can't judge the dark then, so the bolt goes grey and skips it.
- Exposure locked by holding the picture: the lock lets go for the flash photo and comes back after
  it. Focus stays locked.
- White balance on automatic: flash photos get daylight colours (5500 K), since the live picture
  never shows the flash's light. A white balance you set is used as it is.
- RAW works with all of it. The low-light ISO adjustment stays out of flash photos.

**When lights go off.** The torch and the white border go off when you open the gallery, switch
cameras, turn RAW on or off, leave the app, or the camera fails. They don't come back by themselves.
Full brightness is a wish of still's own window, so your brightness setting is never touched.

**Limits:**

- The flash fires once per photo. There is no red-eye reduction.
- Cameras differ in how their flash meters. still uses Android's standard flash sequence and has no
  tuning for any one phone.
- The white border can't be brighter than the screen. It reaches a face at arm's length, not a room.
- Colour under mixed light (a warm lamp and the flash) is a compromise, as with any flash.

## Building

From the repository's root, with what [the root README](../../README.md#building) lists:

```sh
shared/android/apk.sh still            # zig-out/still.apk, release-safe build
shared/android/apk.sh still install    # ... and install it over adb
OPTIMIZE=fast shared/android/apk.sh still
zig build test-still                   # the tests that run on this PC
```

The tests need no phone. Some check the parts without Android (DNG, text, layout, the self-timer,
the light's timing). The others run the app's own thread and camera code against a pretend phone
(`test/phone.zig`), with a camera, a lamp, a screen and a clock: every mode, every way a photo can
be called off, a camera that fails, and long random sessions. They can't show how a real flash photo
looks.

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
| `src/flip.zig` | the blur that covers a change of camera: its timing (tested on the PC) |
| `src/shutter.zig` | self-timer, cancellation and looper deadlines |
| `src/light.zig` | flash, torch and screen light: what each camera offers, and when a photo may start |
| `src/low_light.zig` | Motion check and low-light exposure selection |
| `src/camera.zig` | Camera2 (NDK): live picture, photos, RAW, controls |
| `src/controls.zig` | the pro controls' stops, dials and buttons |
| `src/tap_focus.zig` | after a tap: when the exposure may follow the lens (tested on the PC) |
| `src/focus.zig` | the focus ring and the manual focus dial |
| `src/overlay.zig` | grid, level, icons |
| `src/gpu.zig` | EGL / OpenGL ES 3 drawing |
| `src/text.zig` | text: zui lays it out; one texture per size, made when the size is first drawn |
| `src/text_bake.zig` | each size's letters, rasterised by zui and packed into one bitmap (tested on the PC) |
| `src/fonts/` | Inter SemiBold, subset to the letters still writes (18 KB), and its licence |
| `src/store.zig` | saving JPEG and DNG through MediaStore |
| `src/dng.zig` | the DNG writer |
| `src/exif.zig` | flips a JPEG through its EXIF orientation tag, for mirrored selfies |
| `src/library.zig` | listing, decoding, sharing and trashing the app's photos |
| `src/gallery.zig` | the gallery's grid and viewer |
| `src/settings.zig` | the few things remembered between runs |
| `src/jni.zig` | calls into Android's Java side, such as the window's brightness |
| `src/work_queue.zig` | jobs for the saver and the photo decoder |
| `src/pure_tests.zig` | the tests that need no Android |
| `test/` | the app and its camera code on a pretend phone |
| `still.zig` | still's part of the repo build: `libstill.so`, linked against the NDK and zui |

Status and what's next: [docs/PLAN.md](docs/PLAN.md).
