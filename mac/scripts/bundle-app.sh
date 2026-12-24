#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MAC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="iDroid.app"
APP_VERSION="${IDROID_BASE_VERSION:-0.0.1}"
APP_BUILD="${IDROID_BUILD_NUMBER:-1}"
BUILD_DIR="$MAC_DIR/build"
APP_DIR="$BUILD_DIR/$APP_NAME"

cd "$MAC_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/IDroidMac"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/IDroidMac"
chmod +x "$APP_DIR/Contents/MacOS/IDroidMac"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>IDroidMac</string>
    <key>CFBundleIdentifier</key>
    <string>com.idroid.mac</string>
    <key>CFBundleName</key>
    <string>iDroid</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>iDroid connects securely to your Android phone over your local Wi-Fi network.</string>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>iDroid uses Bluetooth LE on demand to wake your paired Android phone's mobile hotspot when there is no Wi-Fi.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_idroid._tcp</string>
    </array>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_DIR"
echo "Built bundle at: $APP_DIR"
