#!/usr/bin/env bash
# Builds zig-out/<app>.apk for apps/<app>: lib<app>.so (zig build) plus the app's manifest,
# resources and Kotlin, signed. No Gradle: kotlinc, R8, aapt2, zipalign and apksigner.
#   shared/android/apk.sh <app>            release-safe build
#   shared/android/apk.sh <app> install    ... then install it on the phone over adb
# kotlinc comes from mise (mise.toml); KOTLIN_HOME points at another Kotlin compiler.
# OPTIMIZE picks another zig build mode. KEYSTORE picks the signing key (default: the standard
# Android debug key, made if missing). An app's updates must always be signed with the same key.
set -euo pipefail
cd "$(dirname "$0")/../.."

APP=${1:?usage: shared/android/apk.sh <app> [install]}
DIR=apps/$APP
[[ -f $DIR/android/AndroidManifest.xml ]] || { echo "no $DIR/android/AndroidManifest.xml" >&2; exit 1; }

SDK=${ANDROID_HOME:-$HOME/Android/Sdk}
TOOLS=$SDK/build-tools/37.0.0
ANDROID_JAR=$SDK/platforms/android-37.0/android.jar
KEYSTORE=${KEYSTORE:-$HOME/.android/debug.keystore}
OUT=zig-out/apk-$APP

zig build -Doptimize="${OPTIMIZE:-safe}"

# The standard Android debug key (the same one Android Studio makes), if there isn't one yet.
if [[ ! -f $KEYSTORE && $KEYSTORE == "$HOME/.android/debug.keystore" ]]; then
    mkdir -p "$(dirname "$KEYSTORE")"
    keytool -genkeypair -keystore "$KEYSTORE" -storepass android -alias androiddebugkey \
        -keypass android -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1
fi

rm -rf "$OUT" && mkdir -p "$OUT/stage/lib/arm64-v8a"
cp "zig-out/lib/lib$APP.so" "$OUT/stage/lib/arm64-v8a/"
"$TOOLS/aapt2" compile --dir "$DIR/android/res" -o "$OUT/res.zip"
# --proguard writes keep rules for every class the manifest names (an app's receivers).
"$TOOLS/aapt2" link -I "$ANDROID_JAR" --manifest "$DIR/android/AndroidManifest.xml" -o "$OUT/base.apk" \
    --proguard "$OUT/keep.pro" "$OUT/res.zip"
# The app's Kotlin, if it has any. R8 turns it into classes.dex and keeps only the code those
# classes reach, so Kotlin's standard library (1.9 MB) adds about 1 KB.
# A zui app's build also installs zui-roid's Kotlin host (ZuiActivity) in zig-out/kotlin/<app>.
KOTLIN_DIRS=()
for d in "$DIR/android/kotlin" "zig-out/kotlin/$APP"; do [[ -d $d ]] && KOTLIN_DIRS+=("$d"); done
if (( ${#KOTLIN_DIRS[@]} )); then
    KOTLIN_HOME=${KOTLIN_HOME:-$(mise where kotlin)/kotlinc}
    mkdir -p "$OUT/dex"
    "$KOTLIN_HOME/bin/kotlinc" -jvm-target 17 -no-reflect -Werror -classpath "$ANDROID_JAR" \
        -d "$OUT/classes.jar" $(find "${KOTLIN_DIRS[@]}" -name '*.kt')
    # The JetBrains null annotations are read at compile time only: on the classpath, not in the APK.
    java -cp "$TOOLS/lib/d8.jar" com.android.tools.r8.R8 --release --min-api 31 --lib "$ANDROID_JAR" \
        --classpath "$KOTLIN_HOME/lib/annotations-13.0.jar" \
        --pg-conf "$OUT/keep.pro" --pg-conf shared/android/r8.pro --output "$OUT/dex" \
        "$OUT/classes.jar" "$KOTLIN_HOME/lib/kotlin-stdlib.jar"
    (cd "$OUT/dex" && zip -q ../base.apk classes.dex)
fi
# Stored, not compressed, so Android maps the library straight from the APK.
(cd "$OUT/stage" && zip -q -0 -r ../base.apk lib)
"$TOOLS/zipalign" -f -P 16 4 "$OUT/base.apk" "$OUT/aligned.apk"
"$TOOLS/apksigner" sign --ks "$KEYSTORE" --ks-pass "pass:${KEYSTORE_PASS:-android}" --key-pass "pass:${KEY_PASS:-${KEYSTORE_PASS:-android}}" \
    --out "zig-out/$APP.apk" "$OUT/aligned.apk"
rm -rf "$OUT"
echo "zig-out/$APP.apk ($(du -h "zig-out/$APP.apk" | cut -f1))"

if [[ ${2:-} == install ]]; then
    adb install -r "zig-out/$APP.apk"
fi
