#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="Hi Pinger"
VERSION="${1:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
MIN_MACOS="${MIN_MACOS:-11.0}"

DIST_DIR="${SCRIPT_DIR}/dist"
STAGE_DIR="${DIST_DIR}/stage"
DMG_STAGE="${DIST_DIR}/dmg_root"
APP_BUNDLE="${STAGE_DIR}/${APP_NAME}.app"
EXECUTABLE_PATH="${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

ZIP_NAME="Hi-Pinger-v${VERSION}-macOS-universal.zip"
DMG_NAME="Hi-Pinger-v${VERSION}-macOS-universal.dmg"
CHECKSUM_FILE="${DIST_DIR}/SHA256SUMS.txt"

if [ ! -f "main.swift" ]; then
    echo "Error: main.swift not found in $SCRIPT_DIR"
    exit 1
fi

echo "🧹 Cleaning dist directory..."
rm -rf "$DIST_DIR"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources" "${DMG_STAGE}"

if [ -f "Resources/AppIcon.icns" ]; then
    cp "Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi
if [ -f "Resources/AppLogo.png" ]; then
    cp "Resources/AppLogo.png" "${APP_BUNDLE}/Contents/Resources/AppLogo.png"
    sips -Z 84 "${APP_BUNDLE}/Contents/Resources/AppLogo.png" >/dev/null 2>&1 || true
fi

echo "🔨 Compiling arm64 slice (macOS ${MIN_MACOS}+)..."
swiftc -O -target "arm64-apple-macos${MIN_MACOS}" main.swift -o "${STAGE_DIR}/hipinger-arm64"

echo "🔨 Compiling x86_64 slice (macOS ${MIN_MACOS}+)..."
swiftc -O -target "x86_64-apple-macos${MIN_MACOS}" main.swift -o "${STAGE_DIR}/hipinger-x86_64"

echo "🧩 Creating universal binary..."
lipo -create -output "$EXECUTABLE_PATH" "${STAGE_DIR}/hipinger-arm64" "${STAGE_DIR}/hipinger-x86_64"
strip -x "$EXECUTABLE_PATH"
chmod +x "$EXECUTABLE_PATH"

echo "📝 Writing Info.plist (v${VERSION}, build ${BUILD_NUMBER})..."
cat << EOF > "${APP_BUNDLE}/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Hi Pinger</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.hipinger</string>
    <key>CFBundleName</key>
    <string>Hi Pinger</string>
    <key>CFBundleDisplayName</key>
    <string>Hi Pinger</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

echo "✍️  Ad-hoc signing app bundle..."
codesign --force --deep --sign - --identifier "com.local.hipinger" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "📦 Creating ZIP archive..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "${DIST_DIR}/${ZIP_NAME}"

echo "💿 Creating DMG image..."
cp -R "$APP_BUNDLE" "${DMG_STAGE}/${APP_NAME}.app"
ln -s /Applications "${DMG_STAGE}/Applications"
hdiutil create \
    -volname "${APP_NAME} v${VERSION}" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format UDZO \
    "${DIST_DIR}/${DMG_NAME}" >/dev/null

echo "🧹 Removing staging files..."
rm -rf "$STAGE_DIR" "$DMG_STAGE"

echo "🔐 Generating SHA-256 checksums..."
(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > "$(basename "$CHECKSUM_FILE")")

echo ""
echo "✅ Release v${VERSION} artifacts ready in ${DIST_DIR}:"
ls -lh "$DIST_DIR"
echo ""
cat "$CHECKSUM_FILE"
