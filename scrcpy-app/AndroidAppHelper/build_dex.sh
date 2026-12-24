#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_JAR="${1:-$SCRIPT_DIR/../ADBClient/scrcpy-app-helper}"
TOOLS_DIR="${ANDROID_DEX_TOOLS_DIR:-/Users/mac/Library/Application Support/orca/agy-sessions/08a402e8a312561b416ae075ae73acfa/brain/a42ccead-1b76-4872-8629-8d7e50dfaa76/scratch/android-dex-tools}"
JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home}"

JAVAC="$JAVA_HOME/bin/javac"
JAVA="$JAVA_HOME/bin/java"

if [ ! -x "$JAVAC" ]; then
  echo "ERROR: javac not found at $JAVAC" >&2
  exit 1
fi
if [ ! -f "$TOOLS_DIR/android.jar" ] || [ ! -f "$TOOLS_DIR/r8.jar" ]; then
  echo "ERROR: android.jar or r8.jar missing in $TOOLS_DIR" >&2
  exit 1
fi

BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT

mkdir -p "$BUILD_TMP/classes"
"$JAVAC" \
  -source 1.8 -target 1.8 \
  -encoding UTF-8 \
  -cp "$TOOLS_DIR/android.jar" \
  -d "$BUILD_TMP/classes" \
  "$SCRIPT_DIR/src/com/scrcpy/helper/AppHelperMain.java"

CLASS_FILES=("$BUILD_TMP/classes/com/scrcpy/helper/"*.class)
TMP_JAR="$BUILD_TMP/scrcpy-app-helper.jar"
"$JAVA" -cp "$TOOLS_DIR/r8.jar" com.android.tools.r8.D8 \
  --min-api 24 \
  --lib "$TOOLS_DIR/android.jar" \
  --output "$TMP_JAR" \
  "${CLASS_FILES[@]}"

cp -f "$TMP_JAR" "$OUT_JAR"
ls -lh "$OUT_JAR"
echo "Successfully built DEX bundle -> $OUT_JAR"
