# zroid-tools

Small Android apps written in Zig, with almost no Java and no Gradle. Each app is a native
library (`NativeActivity`) drawn on the GPU, packed into an APK by one shell script.

| App | What it is |
| --- | --- |
| [Tempo](apps/tempo) | a focus timer and task list, with reminders |

A sound meter and a calculator are planned.

## Layout

```
apps/<app>/            one app: src/, android/ (manifest, res, any Java), <app>.zig, README.md
shared/android/        what every app uses
  ndk.zig              building a native Android library with Zig and the NDK
  apk.sh               packing and signing an app's APK
build.zig              the repo build: each app adds itself here
```

## Building

You need:

- Zig 0.17.1;
- the Android SDK, with `platforms;android-37.0`, `build-tools;37.0.0` and `ndk;30.0.16248370`,
  in `~/Android/Sdk` or `$ANDROID_HOME`;
- a JDK, for `keytool`, `apksigner` and compiling any Java. A runtime that includes the
  `jdk.compiler` module is enough: the script runs `java -m jdk.compiler/...` and needs no
  `javac` command.

```sh
zig build                              # every app's native library, in zig-out/lib/
zig build test                         # every app's tests that run on the PC
shared/android/apk.sh tempo            # zig-out/tempo.apk
shared/android/apk.sh tempo install    # ... and install it over adb
```

APKs are signed with the standard Android debug key unless `KEYSTORE` (and `KEYSTORE_PASS`) name
another. Android installs an update only if it's signed with the same key as the copy on the
phone, so keep using one key per app.

## Adding an app

1. Make `apps/<app>/` with `src/main.zig`, `android/AndroidManifest.xml` (package
   `io.github.fakelozic.<app>`, `android.app.lib_name` = `<app>`) and `android/res/`.
2. Write `apps/<app>/<app>.zig` with an `add` function, as [Tempo's](apps/tempo/tempo.zig) does:
   it builds `lib<app>.so` with `Ndk.nativeLibrary` and adds its PC tests.
3. Call it from `build.zig`.

Code that a second app needs from Tempo (JNI helpers, logcat logging, notifications) moves to
`shared/android/` when that app arrives.

## Licence

MIT (see [LICENSE](LICENSE)). Third-party code and fonts are listed in
[THIRD_PARTY.md](THIRD_PARTY.md).
