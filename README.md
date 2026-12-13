# zroid-tools

Small Android apps written in Zig, with a little Kotlin where Android needs it, and no Gradle. Each app is a native
library (`NativeActivity`) drawn on the GPU, packed into an APK by one shell script.

| App | What it is |
| --- | --- |
| [Tempo](apps/tempo) | a focus timer and task list, with reminders |
| [Calculator](apps/calculator) | an everyday calculator, with history and three themes |
| [still](apps/still) | a fast camera that keeps pictures the way the sensor saw them, with RAW |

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

The build fetches [zui](https://github.com/fakelozic/zui), the Zig UI library the apps are moving
onto, at the commit `build.zig.zon` names. still uses its text and threads already; Tempo reads
its fonts and rasterises its text and icons with it.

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

On the kit (shared/android/kit), as the calculator is:

1. Make `apps/<app>/` with `src/main.zig` (export `ANativeActivity_onCreate`, see
   [kit/README.md](shared/android/kit/README.md)), `src/app.zig` (the `App`), `src/pure_tests.zig`
   (the tests that run on the PC), `android/AndroidManifest.xml` (package
   `io.github.fakelozic.<app>`, `android.app.lib_name` = `<app>`) and `android/res/`.
2. Add `_ = app.add(b, &ndk, optimize, tests, .{ .name = "<app>" });` to `build.zig`.

Tempo still has its own copy of the engine (it has glass, a database and notifications the kit
doesn't); it moves onto the kit later.

## Licence

MIT (see [LICENSE](LICENSE)). Third-party code and fonts are listed in
[THIRD_PARTY.md](THIRD_PARTY.md).
