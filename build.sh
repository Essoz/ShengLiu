#!/bin/bash
set -euo pipefail
SOURCE_DIR="$(cd "$(dirname "$0")" && pwd)"
TASK_DIR="$SOURCE_DIR"
APP_DIR="$TASK_DIR/dist/ShengLiu.app"
BUILD_DIR="$TASK_DIR/.build/build"
MODULE_CACHE="${SHENGLIU_MODULE_CACHE:-$BUILD_DIR/module-cache}"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$MODULE_CACHE"
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 \
  -sdk "$(xcrun --show-sdk-path)" -module-cache-path "$MODULE_CACHE" \
  "$SOURCE_DIR"/Sources/*.swift -o "$APP_DIR/Contents/MacOS/ShengLiu"
cp "$SOURCE_DIR/asr_worker.py" "$APP_DIR/Contents/Resources/asr_worker.py"
cp "$SOURCE_DIR/sentence_polisher.py" "$APP_DIR/Contents/Resources/sentence_polisher.py"
cp "$SOURCE_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$SOURCE_DIR/LICENSE" "$APP_DIR/Contents/Resources/LICENSE"
cp "$SOURCE_DIR/THIRD_PARTY_NOTICES.md" "$APP_DIR/Contents/Resources/THIRD_PARTY_NOTICES.md"
mkdir -p "$APP_DIR/Contents/Resources/licenses"
cp "$SOURCE_DIR/licenses/Qwen-Apache-2.0.txt" "$APP_DIR/Contents/Resources/licenses/Qwen-Apache-2.0.txt"
# Documents' file provider can re-add FinderInfo between xattr and codesign.
# Sign a temporary clone outside that provider, then copy only the signed
# executable and resource seal back. No quarantine or security flags are changed.
SIGN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/shengliu-sign.XXXXXX")"
trap 'rm -rf "$SIGN_DIR"' EXIT
cp -cR "$APP_DIR" "$SIGN_DIR/ShengLiu.app"
xattr -dr com.apple.FinderInfo "$SIGN_DIR/ShengLiu.app" 2>/dev/null || true
codesign --force --sign - --identifier local.shengliu.dictation "$SIGN_DIR/ShengLiu.app"
codesign --verify --strict "$SIGN_DIR/ShengLiu.app"
cp "$SIGN_DIR/ShengLiu.app/Contents/MacOS/ShengLiu" "$APP_DIR/Contents/MacOS/ShengLiu"
mkdir -p "$APP_DIR/Contents/_CodeSignature"
cp "$SIGN_DIR/ShengLiu.app/Contents/_CodeSignature/CodeResources" "$APP_DIR/Contents/_CodeSignature/CodeResources"
# The final Documents copy gets file-provider metadata again. Its executable
# and sealed resources still verify; strict metadata checking was done above.
codesign --verify "$APP_DIR"
# Reflect an in-place update in Finder's bundle modification date too.
touch "$APP_DIR"
printf 'Built: %s\n' "$APP_DIR"
