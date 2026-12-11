#!/usr/bin/env bash
# Builds zig-out/<app>.apk for apps/<app>: lib<app>.so (zig build) plus the app's manifest,
# resources and Java, signed. No Gradle: javac, d8, aapt2, zipalign and apksigner.
#   shared/android/apk.sh <app>            release-safe build
#   shared/android/apk.sh <app> install    ... then install it on the phone over adb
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
"$TOOLS/aapt2" link -I "$ANDROID_JAR" --manifest "$DIR/android/AndroidManifest.xml" -o "$OUT/base.apk" "$OUT/res.zip"
# The app's Java, if it has any. javac comes from the JDK's own module, so a Java runtime with
# jdk.compiler is enough; d8 turns the classes into classes.dex.
if [[ -d $DIR/android/java ]]; then
    mkdir -p "$OUT/classes" "$OUT/dex"
    java -m jdk.compiler/com.sun.tools.javac.Main -source 17 -target 17 -Xlint:-options \
        -classpath "$ANDROID_JAR" \
        -d "$OUT/classes" $(find "$DIR/android/java" -name '*.java')
    "$TOOLS/d8" --min-api 31 --lib "$ANDROID_JAR" --output "$OUT/dex" $(find "$OUT/classes" -name '*.class')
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
