#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ "${1:-}" == "--ci" ]]; then
  export LIVEWALLPAPER_CI=1
fi
export LIVEWALLPAPER_REPO_ROOT="$PROJECT_DIR"
TMP_BIN="$(mktemp /tmp/livewallpaper_tests.XXXXXX)"
trap 'rm -f "$TMP_BIN"' EXIT

echo "=== [1/2] Python Unit & Integration Tests ==="
python3 -m unittest discover -s "$PROJECT_DIR/Tests" -v

echo ""
echo "=== [2/2] Swift Unit & Integration Tests ==="
SWIFT_SOURCES=()
for f in "$PROJECT_DIR"/Sources/*.swift; do
  if [[ "$(basename "$f")" != "main.swift" ]]; then
    SWIFT_SOURCES+=("$f")
  fi
done

swiftc \
  -swift-version 5 \
  -target arm64-apple-macosx14.0 \
  -framework Cocoa \
  -framework SwiftUI \
  -framework CoreImage \
  -framework Metal \
  -framework MetalKit \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework VideoToolbox \
  -framework QuartzCore \
  "${SWIFT_SOURCES[@]}" \
  "$PROJECT_DIR/Tests/run_swift_tests.swift" \
  -o "$TMP_BIN"

"$TMP_BIN"
