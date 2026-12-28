#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$APP_ROOT/.." && pwd)"
CALL_PWD="$(pwd)"

RAW_OUT="${1:-$REPO_ROOT/build/HermesWX.app}"
case "$RAW_OUT" in
  /*) OUT_APP="$RAW_OUT" ;;
  *)  OUT_APP="$CALL_PWD/$RAW_OUT" ;;
esac

cd "$APP_ROOT"
echo "==> Building HermesWX (release)..."
swift build -c release

BIN_PATH="$APP_ROOT/.build/release/HermesWX"
if [ ! -f "$BIN_PATH" ]; then
  BIN_PATH="$(swift build -c release --show-bin-path)/HermesWX"
fi

echo "==> Assembling $OUT_APP..."
rm -rf "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources"
cp -f "$BIN_PATH" "$OUT_APP/Contents/MacOS/HermesWX"
cp -f "$APP_ROOT/Resources/Info.plist" "$OUT_APP/Contents/Info.plist"
if [ -f "$APP_ROOT/Resources/AppIcon.icns" ]; then
  cp -f "$APP_ROOT/Resources/AppIcon.icns" "$OUT_APP/Contents/Resources/AppIcon.icns"
fi
chmod +x "$OUT_APP/Contents/MacOS/HermesWX"

echo "==> Ad-hoc signing $OUT_APP..."
codesign --force --deep --sign - "$OUT_APP"

echo "Built: $OUT_APP"
