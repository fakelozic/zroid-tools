# zroid-tools

Android apps built with Zig and the Android NDK. Each app packages a native library
behind a `NativeActivity`. A [shared script](shared/android/apk.sh) builds and signs
the APK without Gradle.

| App | What you can do |
|---|---|
| [Tempo](apps/tempo/README.md) | Plan tasks, run focus sessions and snooze reminders. |
| [Calculator](apps/calculator/README.md) | Calculate percentages, use scientific functions and reuse previous answers. |
| [still](apps/still/README.md) | Take photos with minimal processing and capture RAW files on supported cameras. |

A sound meter is planned.

## Layout

```
apps/<app>/            one app: src/, android/ (manifest, res, any Kotlin), <app>.zig, README.md
shared/android/        what every app uses
  ndk.zig              building a native Android library with Zig and the NDK
  apk.sh               packing and signing an app's APK
  app.zig              the build for an app on the kit
  kit/                 the kit: Tempo's engine for new apps (see kit/README.md)
build.zig              the repo build: each app adds itself here
```

## Building

You need:

- Zig 0.17.1;
- the Android SDK, with `platforms;android-37.0`, `build-tools;37.0.0` and `ndk;30.0.16248370`,
  in `~/Android/Sdk` or `$ANDROID_HOME`;
- the Kotlin compiler, for the apps' Android code: `mise install` in the repository gets the
  version `mise.toml` names (or point `KOTLIN_HOME` at another);
- a Java runtime, for `keytool`, `apksigner`, the Kotlin compiler and R8, which shrinks the
  Kotlin to what the app uses.

The build fetches the [zui](https://github.com/fakelozic/zui) revision pinned in
[build.zig.zon](build.zig.zon). Tempo uses its fonts and rasteriser to prepare text
and icons for the GPU. still uses it for text and thread coordination. Calculator is a whole zui
app: it runs on [zui-roid](https://github.com/fakelozic/zui-roid), which brings its own zui.

```sh
zig build                              # every app's native library, in zig-out/lib/
zig build test                         # every app's tests that run on the PC
shared/android/apk.sh tempo            # zig-out/tempo.apk
shared/android/apk.sh tempo install    # ... and install it over adb
shared/android/apk.sh still install    # any app by its folder name
```

APKs are signed with the standard Android debug key unless `KEYSTORE` (and `KEYSTORE_PASS`) name
another. Android installs an update only if it's signed with the same key as the copy on the
phone, so keep using one key per app.

## Adding an app

On zui, as the calculator is:

1. Make `apps/<app>/` with `<app>.zig` (its part of the build: an `add` that builds
   `lib<app>.so` with `ndk.nativeLibrary`, takes zui and the Android side from the
   [zui-roid](https://github.com/fakelozic/zui-roid) dependency, installs its `kotlin` into
   `zig-out/kotlin/<app>` for `apk.sh`, and adds its PC tests),
   `src/main.zig` (zui-roid's `exportActivity` with the app's view), `android/AndroidManifest.xml`
   (package `io.github.fakelozic.<app>`, activity `io.github.fakelozic.zui.ZuiActivity`,
   `android.app.lib_name` = `<app>`) and `android/res/`.
2. Add `_ = @import("apps/<app>/<app>.zig").add(b, &ndk, optimize, tests);` to `build.zig`.

The kit (shared/android/kit) has no app on it now; its tests still run. Tempo has its own copy of
the engine (glass, a database and notifications the kit doesn't); it moves onto zui later.

## Licence

MIT (see [LICENSE](LICENSE)). Third-party code and fonts are listed in
[THIRD_PARTY.md](THIRD_PARTY.md).
