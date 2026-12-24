#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_APK="${1:-$SCRIPT_DIR/../ADBClient/scrcpy-companion-apk}"
TOOLS_DIR="${ANDROID_DEX_TOOLS_DIR:-/Users/mac/Library/Application Support/orca/agy-sessions/08a402e8a312561b416ae075ae73acfa/brain/a42ccead-1b76-4872-8629-8d7e50dfaa76/scratch/android-dex-tools}"
JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home}"
KEYSTORE="$SCRIPT_DIR/companion-debug.keystore"

JAVAC="$JAVA_HOME/bin/javac"
JAVA="$JAVA_HOME/bin/java"
KEYTOOL="$JAVA_HOME/bin/keytool"
AAPT2="$TOOLS_DIR/aapt2_bin/aapt2"
ZIPALIGN="$TOOLS_DIR/bt34/android-14/zipalign"
APKSIGNER_JAR="$TOOLS_DIR/bt34/android-14/lib/apksigner.jar"
ANDROID_JAR="$TOOLS_DIR/android.jar"
R8_JAR="$TOOLS_DIR/r8.jar"

# Generate deterministic signing keystore once so APK upgrades succeed cleanly via `pm install -r`
if [ ! -f "$KEYSTORE" ]; then
  "$KEYTOOL" -genkeypair -v \
    -keystore "$KEYSTORE" \
    -storepass scrcpy123 \
    -keypass scrcpy123 \
    -alias scrcpycompanion \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=Scrcpy Companion,OU=Remote,O=Scrcpy,L=Local,ST=Local,C=US" >/dev/null 2>&1
fi

BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT

mkdir -p "$BUILD_TMP/classes" "$BUILD_TMP/dex" "$BUILD_TMP/apk"

# 1. Compile Java sources
"$JAVAC" \
  -source 1.8 -target 1.8 \
  -encoding UTF-8 \
  -cp "$ANDROID_JAR" \
  -d "$BUILD_TMP/classes" \
  "$SCRIPT_DIR/src/com/scrcpy/remote/companion/"*.java

# 2. Convert .class -> classes.dex via R8/D8
CLASS_FILES=("$BUILD_TMP/classes/com/scrcpy/remote/companion/"*.class)
"$JAVA" -cp "$R8_JAR" com.android.tools.r8.D8 \
  --min-api 24 \
  --lib "$ANDROID_JAR" \
  --output "$BUILD_TMP/dex" \
  "${CLASS_FILES[@]}"

# 3. Link AndroidManifest.xml into base APK via aapt2
"$AAPT2" link \
  -I "$ANDROID_JAR" \
  --manifest "$SCRIPT_DIR/AndroidManifest.xml" \
  --min-sdk-version 24 \
  --target-sdk-version 34 \
  -o "$BUILD_TMP/apk/base.apk"

# 4. Pack classes.dex into APK
(cd "$BUILD_TMP/dex" && zip -q -u "$BUILD_TMP/apk/base.apk" classes.dex)

# 5. Zipalign (4-byte alignment)
"$ZIPALIGN" -f 4 "$BUILD_TMP/apk/base.apk" "$BUILD_TMP/apk/aligned.apk"

# 6. Sign with APK Signature Scheme v1 + v2 + v3 via official apksigner
"$JAVA" -jar "$APKSIGNER_JAR" sign \
  --ks "$KEYSTORE" \
  --ks-key-alias scrcpycompanion \
  --ks-pass pass:scrcpy123 \
  --key-pass pass:scrcpy123 \
  --v1-signing-enabled true \
  --v2-signing-enabled true \
  --v3-signing-enabled true \
  --out "$BUILD_TMP/apk/signed.apk" \
  "$BUILD_TMP/apk/aligned.apk"

# 7. Verify signature
"$JAVA" -jar "$APKSIGNER_JAR" verify --verbose "$BUILD_TMP/apk/signed.apk"

cp -f "$BUILD_TMP/apk/signed.apk" "$OUT_APK"
ls -lh "$OUT_APK"
echo "Successfully built & v2/v3 signed Android Companion APK -> $OUT_APK"
