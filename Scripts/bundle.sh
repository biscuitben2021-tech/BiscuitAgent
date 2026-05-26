#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$PROJECT_DIR/build"
APP_DIR="$BUILD_DIR/Biscuits.app"

echo "Building Biscuits..."
cd "$PROJECT_DIR"
swift build -c release 2>&1

BINARY=$(swift build -c release --show-bin-path)/Biscuits

echo "Creating app bundle..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BINARY" "$APP_DIR/Contents/MacOS/Biscuits"
cp "$PROJECT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
echo -n "APPL????" > "$APP_DIR/Contents/PkgInfo"

echo ""
echo "Done! App bundle created at:"
echo "  $APP_DIR"
echo ""
echo "To open: open \"$APP_DIR\""
