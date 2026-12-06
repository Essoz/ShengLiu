#!/bin/bash
# Download, verify and install a pinned release. No app is launched.
set -euo pipefail
VERSION="${1:-0.1.13}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'Invalid version\n' >&2; exit 1; }
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { printf 'Apple Silicon macOS is required.\n' >&2; exit 1; }
BASE="https://github.com/Essoz/ShengLiu/releases/download/v$VERSION"
ARCHIVE="ShengLiu-v$VERSION-macos-arm64.zip"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/shengliu-install.XXXXXX")"
INCOMING=""
cleanup() {
    rm -rf "$STAGING"
    if [[ -n "$INCOMING" ]]; then rm -rf "$INCOMING"; fi
}
trap cleanup EXIT
cd "$STAGING"
curl --fail --location --retry 3 "$BASE/SHA256SUMS" -o SHA256SUMS
PARTS=()
while read -r digest name extra; do
    [[ "$digest" =~ ^[a-f0-9]{64}$ && -z "${extra:-}" ]] || { printf 'Invalid checksum manifest\n' >&2; exit 1; }
    if [[ "$name" == "$ARCHIVE.part"* ]]; then
        suffix="${name#"$ARCHIVE.part"}"
        [[ "$suffix" =~ ^[0-9]{2}$ ]] || { printf 'Invalid archive part name\n' >&2; exit 1; }
        PARTS+=("$name")
        curl --fail --location --retry 3 "$BASE/$name" -o "$name"
    elif [[ "$name" != "$ARCHIVE" ]]; then
        printf 'Unexpected file in manifest\n' >&2; exit 1
    fi
done < SHA256SUMS
[[ ${#PARTS[@]} -gt 0 ]] || { printf 'No archive parts in release\n' >&2; exit 1; }
cat "${PARTS[@]}" > "$ARCHIVE"
shasum -a 256 -c SHA256SUMS
rm -- "${PARTS[@]}"
ditto -x -k "$ARCHIVE" extracted
APP="$STAGING/extracted/ShengLiu.app"
codesign --verify "$APP"
[[ "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")" == local.shengliu.dictation ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")" == "$VERSION" ]]
if pgrep -x ShengLiu >/dev/null; then
    printf 'Quit ShengLiu and rerun the installer.\n' >&2; exit 1
fi
DESTINATION="$HOME/Applications/ShengLiu.app"
mkdir -p "$HOME/Applications"
# Stage on the destination volume so the final rename is atomic.
INCOMING="$(mktemp -d "$HOME/Applications/.shengliu-install.XXXXXX")"
ditto "$APP" "$INCOMING/ShengLiu.app"
codesign --verify "$INCOMING/ShengLiu.app"
BACKUP=""
if [[ -e "$DESTINATION" ]]; then
    BACKUP="$HOME/Applications/ShengLiu-backup-$(date +%Y%m%d-%H%M%S)-$$.app"
    mv "$DESTINATION" "$BACKUP"
fi
if ! mv "$INCOMING/ShengLiu.app" "$DESTINATION"; then
    if [[ -n "$BACKUP" ]]; then mv "$BACKUP" "$DESTINATION"; fi
    exit 1
fi
rmdir "$INCOMING"
INCOMING=""
printf 'Installed %s\n' "$DESTINATION"
if [[ -n "$BACKUP" ]]; then printf 'Previous app saved as %s\n' "$BACKUP"; fi
