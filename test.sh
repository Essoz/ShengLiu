#!/bin/bash
set -euo pipefail
SOURCE_DIR="$(cd "$(dirname "$0")" && pwd)"
TASK_DIR="$SOURCE_DIR"
BUILD_DIR="$TASK_DIR/.build/build"
PYTHON="$TASK_DIR/dist/ShengLiu.app/Contents/Resources/Python/bin/python3"
mkdir -p "$BUILD_DIR/module-cache"
swiftc -O -module-cache-path "$BUILD_DIR/module-cache" "$SOURCE_DIR/Sources/Transcript.swift" \
  "$SOURCE_DIR/Tests/DomainTests.swift" -o "$BUILD_DIR/domain-tests"
"$BUILD_DIR/domain-tests"
swiftc -O -module-cache-path "$BUILD_DIR/module-cache" "$SOURCE_DIR/Sources/FocusSearch.swift" \
  "$SOURCE_DIR/Sources/FocusContinuity.swift" \
  "$SOURCE_DIR/Tests/FocusTests.swift" -o "$BUILD_DIR/focus-tests"
"$BUILD_DIR/focus-tests"
swiftc -O -module-cache-path "$BUILD_DIR/module-cache" "$SOURCE_DIR/Sources/Transcript.swift" \
  "$SOURCE_DIR/Sources/FocusContinuity.swift" \
  "$SOURCE_DIR/Sources/ClipboardPaste.swift" "$SOURCE_DIR/Tests/ClipboardTests.swift" -o "$BUILD_DIR/clipboard-tests"
"$BUILD_DIR/clipboard-tests"
swiftc -O -module-cache-path "$BUILD_DIR/module-cache" "$SOURCE_DIR/Sources/Transcript.swift" \
  "$SOURCE_DIR/Sources/AudioCapture.swift" "$SOURCE_DIR/Tests/AudioTests.swift" -o "$BUILD_DIR/audio-tests"
"$BUILD_DIR/audio-tests"
PYTHONDONTWRITEBYTECODE=1 "$PYTHON" -m unittest discover -s "$SOURCE_DIR/Tests" -p 'test_*.py'
