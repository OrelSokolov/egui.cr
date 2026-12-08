#!/bin/bash
# Build the native scroll oracle APK (pure platform widgets — javac + d8 +
# aapt, no Gradle, mirrors the inputs-oracle pipeline). Output:
# scroll-oracle.apk next to this script.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../../.."

SDK="${ANDROID_SDK:-$HOME/Library/Android/sdk}"
[ -d "$SDK" ] || SDK="$HOME/android-sdk"
BT="$SDK/build-tools/34.0.0"
D8="$SDK/build-tools/35.0.0/d8"
[ -x "$D8" ] || D8="$BT/d8"
PLATFORM="$SDK/platforms/android-34/android.jar"

# JDK downloaded by the egui.cr Android pipeline (tmp/android/dl).
JDK="$(find "$ROOT/tmp/android/dl" -maxdepth 1 -name 'jdk-*' -type d | head -1)"
if [ -n "$JDK" ] && [ -x "$JDK/Contents/Home/bin/java" ]; then
  export JAVA_HOME="$JDK/Contents/Home"
  export PATH="$JAVA_HOME/bin:$PATH"
fi
java -version >/dev/null 2>&1 || { echo "ERROR: no working java"; exit 1; }

# Debug keystore shared with the egui.cr APK pipeline.
KS="$ROOT/tmp/android/debug.keystore"

rm -rf "$HERE/classes" "$HERE/apk" "$HERE/gen"
mkdir -p "$HERE/classes" "$HERE/apk" "$HERE/gen"

# Pass 1: generate R.java (no res/ — stock widgets only).
"$BT/aapt" package -f \
  -M "$HERE/AndroidManifest.xml" \
  -I "$PLATFORM" \
  -J "$HERE/gen"

javac --release 8 -cp "$PLATFORM" -d "$HERE/classes" \
  $(find "$HERE/src" "$HERE/gen" -name '*.java')

"$D8" --release --lib "$PLATFORM" --output "$HERE/apk" \
  $(find "$HERE/classes" -name '*.class')

"$BT/aapt" package -f \
  -M "$HERE/AndroidManifest.xml" \
  -I "$PLATFORM" \
  -F "$HERE/app.unaligned.apk" \
  "$HERE/apk"

"$BT/zipalign" -f 4 "$HERE/app.unaligned.apk" "$HERE/scroll-oracle.apk"
"$BT/apksigner" sign --ks "$KS" --ks-pass pass:android \
  --ks-key-alias androiddebugkey --key-pass pass:android \
  "$HERE/scroll-oracle.apk"

echo "APK DONE: $HERE/scroll-oracle.apk"
