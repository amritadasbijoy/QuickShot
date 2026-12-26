#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT_DIR/DerivedData"

echo "Generating Xcode project..."
/opt/homebrew/bin/xcodegen generate --spec "$ROOT_DIR/project.yml"

echo "Building signed Release QuickShot.app..."
xcodebuild \
  -project "$ROOT_DIR/QuickShot.xcodeproj" \
  -scheme QuickShot \
  -configuration Release \
  -destination "platform=macOS" \
  -derivedDataPath "$DERIVED" \
  build

APP_SRC="$DERIVED/Build/Products/Release/QuickShot.app"
APP_DST="/Applications/QuickShot.app"

echo "Installing to $APP_DST..."
killall QuickShot 2>/dev/null || true
rm -rf "$APP_DST"
cp -R "$APP_SRC" "$APP_DST"

echo "Launching QuickShot from $APP_DST..."
open "$APP_DST"
echo "Done."
