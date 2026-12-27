#!/usr/bin/env bash
set -euo pipefail

# Builds standalone WatchWatch.app (native macOS MenuBarExtra companion) + WatchWatch-Mac-<ver>.zip.
# Usage: scripts/build-mac-app.sh [--version 1.0.0] [--build 1] [--sign-identity "Developer ID Application: ..."]
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="1.0.0"
BUILD_NUM="1"
SIGN_ID="-"
BUNDLE_ID="com.systemsolutions.watchwatch.mac"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="${2:?missing version}"; shift 2 ;;
    --build) BUILD_NUM="${2:?missing build}"; shift 2 ;;
    --bundle-id) BUNDLE_ID="${2:?missing bundle-id}"; shift 2 ;;
    --sign-identity) SIGN_ID="${2:?missing identity}"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

echo "[1/4] Building Release watchwatch-server + WatchWatchMac..."
(cd "$REPO_ROOT" && swift build -c release --product watchwatch-server && swift build -c release --product WatchWatchMac)

OUT_DIR="${REPO_ROOT}/.test-artifacts"
APP="${OUT_DIR}/WatchWatch.app"
ZIP="${OUT_DIR}/WatchWatch-Mac-${VERSION}.zip"
ICON_SRC="${REPO_ROOT}/WatchWatchApp/iOS/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
ICONSET="$(mktemp -d)/AppIcon.iconset"
trap 'rm -rf "$(dirname "$ICONSET")"' EXIT

rm -rf "$APP" "$ZIP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"

echo "[2/4] Generating AppIcon.icns from pixel-office 1024px PNG..."
mkdir -p "$ICONSET"
for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$ICON_SRC" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$ICON_SRC" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "[3/4] Assembling WatchWatch.app..."
cp "${REPO_ROOT}/.build/release/WatchWatchMac" "$APP/Contents/MacOS/WatchWatch"
cp "${REPO_ROOT}/.build/release/watchwatch-server" "$APP/Contents/Helpers/watchwatch-server"
chmod +x "$APP/Contents/MacOS/WatchWatch" "$APP/Contents/Helpers/watchwatch-server"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDisplayName</key>
	<string>WatchWatch</string>
	<key>CFBundleExecutable</key>
	<string>WatchWatch</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>WatchWatch</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${BUILD_NUM}</string>
	<key>LSMinimumSystemVersion</key>
	<string>15.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
EOF

echo "[4/4] Signing & zipping (${SIGN_ID})..."
if [[ "$SIGN_ID" == "-" ]]; then
  codesign --force --sign - "$APP/Contents/Helpers/watchwatch-server"
  codesign --force --sign - "$APP"
else
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP/Contents/Helpers/watchwatch-server"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
fi
ditto -c -k --keepParent "$APP" "$ZIP"
echo "MAC_APP_BUILT=${APP}"
echo "MAC_ZIP_BUILT=${ZIP}"
ls -lh "$ZIP"
