#!/bin/bash
# Package the existing app into assets below GitHub's 2 GiB limit.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/dist/ShengLiu.app"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
OUT="$ROOT/dist/v$VERSION"
mkdir -p "$OUT"
ARCHIVE="ShengLiu-v$VERSION-macos-arm64.zip"
[[ ! -e "$OUT/SHA256SUMS" ]] || { printf 'Release artifacts already exist in %s\n' "$OUT" >&2; exit 1; }
codesign --verify "$APP"
ditto -c -k --norsrc --keepParent "$APP" "$OUT/$ARCHIVE"
cd "$OUT"
split -b 1900m -d -a 2 "$ARCHIVE" "$ARCHIVE.part"
shasum -a 256 "$ARCHIVE" "$ARCHIVE".part* > SHA256SUMS
cp "$ROOT/install-release.sh" "$OUT/install-release.sh"
INSTALLER="$ROOT/.build/installer-v$VERSION"
mkdir -p "$INSTALLER"
cp "$ROOT/install-release.sh" "$INSTALLER/Install-ShengLiu.command"
chmod +x "$INSTALLER/Install-ShengLiu.command"
ditto -c -k --norsrc "$INSTALLER" "$OUT/ShengLiu-Installer-v$VERSION.zip"
printf 'Release assets are in %s\nUpload SHA256SUMS and the .part files.\n' "$OUT"
