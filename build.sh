#!/usr/bin/env bash
#
# Builds PulseBar.app from source. Requires the Swift toolchain that ships with
# Xcode or the Xcode Command Line Tools (`xcode-select --install`).
#
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Gauge"
BUNDLE_ID="com.amargupta.gauge"
BUILD_DIR="build"
APP="$BUILD_DIR/$APP_NAME.app"
MACOS_DIR="$APP/Contents/MacOS"

echo "==> Cleaning previous build"
rm -rf "$APP"
mkdir -p "$MACOS_DIR"

echo "==> Compiling (optimized)"
swiftc -O -o "$MACOS_DIR/$APP_NAME" Sources/main.swift \
    -framework Cocoa -framework ServiceManagement

echo "==> Writing Info.plist"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleVersion</key><string>1.0</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleExecutable</key><string>${APP_NAME}</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict>
</plist>
PLIST

if [ -f AppIcon.icns ]; then
    echo "==> Bundling app icon"
    mkdir -p "$APP/Contents/Resources"
    cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

echo "==> Ad-hoc code signing"
codesign --force --sign - "$APP"

echo ""
echo "Done. Built $APP"
echo "Run it with:  open $APP"
