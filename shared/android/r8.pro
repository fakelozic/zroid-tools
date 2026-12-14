# R8 rules for every app's Kotlin (shared/android/apk.sh). aapt2 adds keep rules for the classes
# the manifest names. Names stay readable, so a stack trace in logcat needs no mapping file.
-dontobfuscate
# Methods the native library implements (JNI finds them by name): kept with their names.
-keepclasseswithmembernames class * { native <methods>; }
