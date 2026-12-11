# Status and plan

## Status

**Moved into zroid-tools and onto zui (2026-12-11)**, its history kept. Its text and thread handoff
now come from zui; the camera, the GPU drawing and the Android glue are still its own.
- Text: Android used to draw the letters once at 16 dp (its Java Canvas, over JNI), and the GPU
  scaled that bitmap to every other size. Now zui rasterises Inter SemiBold at each size's exact
  pixel size, with kerning and digits all one width. Checked on a phone at the same weight as
  before, and sharper at 12 and 20 dp.
- Measured on a Nothing phone, warm starts, against the build before the move: the first live
  picture at 350–480 ms, median 377 over 10 starts (before: 430–480 ms, median 440 over 4). The
  ranges overlap, so: no slower, perhaps a little faster. Making a text size takes 1–4 ms (up to
  14 ms on the first start after an install); memory 47.4 MB PSS (before: 48.7).
- Before the move, a release build from the new place was byte-identical to one from the old repo.

**Tested on a phone:**
- startup speed, with the first live picture in about 0.4–0.7 s
- shutter delay, with the exposure starting about 110–150 ms after the press
- JPEG saving, with correct EXIF and orientation, upright and landscape
- grid
- hidden status bar
- manual focus, peaking and loupe
- photos carry no peaking colour
- no-processing preview and JPEG parity (calibrated colour matrix, auto WB, highlight-protected tap-to-expose)
- RAW / DNG with `ExifIFD`, `ActiveArea`, `AsShotNeutral`, and lens-shading gain maps

**Built and installed, not yet tested on a phone:**
- the pro controls row (ISO, shutter, WB, EV) and the app's own metering
- the gallery: grid, viewer gestures, share, info, trash and undo
- front camera
- haptics

## Things to check while using it

- **Back in the gallery.** This relies on `android:enableOnBackInvokedCallback="false"`. If a
  newer Android ignores it, Back closes the app instead of going back to the grid or camera.
  - The fix: register an `OnBackInvokedCallback` through JNI.
- **Haptics.** These are called from the app's own thread. If Android refuses that, they just do
  nothing; the log says so.
  - The fix: post the call to the main thread.
- **Gallery orientation.** Photos are decoded with Android's `AImageDecoder`, which should apply
  the EXIF rotation. Check that portrait photos stand upright in the gallery.
- **RAW.**
  - Check that DNGs open in a raw editor with sensible colour and even corners (the lens-shading
    gain maps).
  - Check how much RAW slows saving and back-to-back shots.
- **Front camera.**
  - Exposure on a tap, mirrored preview, unmirrored photos.
  - The orientation of photos taken in landscape.
- **Long exposures** (shutter over 1/15 s): the live picture stays smooth, and the photo gets
  the real exposure (`CAPTURE_INTENT_MANUAL`).
- **Metering & Auto WB**: ISO/shutter priority, tap-to-expose, and closed-loop auto WB settle
  cleanly without hunting across indoor and daylight lighting.

## Next

1. **Review fixes**, from using it for a few days.
   - More of zui as it gains an Android layer: the log (logcat), the EGL glue and the input.
2. **On-device test pass** over adb for everything listed above.
3. **Polish:**
   - an animation when switching cameras;
   - a shutter animation;
   - a calmer peaking option;
   - remembering the last camera, maybe.
4. **Zero shutter lag**, maybe. The NDK has no reprocessing, so this would mean keeping a ring
   of full-size frames and encoding the chosen one ourselves. A big change, only if the
   ~110–150 ms delay matters in practice.
5. **Release builds:** a real signing key kept outside the repo, and version numbers.

## Security and privacy rules for this repo

- The repo is public. Commits use the GitHub no-reply identity only.
- Never commit any of these:
  - photos, DNGs, screenshots or logs from a real phone;
  - device serial numbers;
  - local paths;
  - keystores or any signing key. The root `.gitignore` covers `*.keystore`, `*.jks` and `*.apk`.
- The debug key's password, `android`, is Android's public default, not a secret. A release key
  must never be committed or written into the scripts.
- The app itself:
  - asks for the camera permission only;
  - has no network access;
  - keeps no analytics;
  - only sees and changes the photos it saved itself.
- Scan the staged files before every push.
