#!/bin/bash
set -e

# Script එක තියෙන folder එකට යන්න
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="Hi Pinger"
APP_BUNDLE="${APP_NAME}.app"
EXECUTABLE_PATH="${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
APP_VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
MIN_MACOS="${MIN_MACOS:-11.0}"

if [ ! -f "main.swift" ]; then
    echo "❌ Error: main.swift ෆයිල් එක මේ folder එකේ ($SCRIPT_DIR) හමුවුණේ නැහැ."
    echo "කරුණාකර main.swift ෆයිල් එක build.sh තියෙන folder එකටම දාලා ආයේ run කරන්න."
    exit 1
fi

# දැනටමත් Hi Pinger run වෙනවා නම් close කරන්න
if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    echo "🔄 දැනට run වෙන ${APP_NAME} close කරමින්..."
    pkill -x "$APP_NAME" || true
    sleep 0.5
fi

echo "📁 App bundle structure එක හදමින්..."
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

if [ -f "Resources/AppIcon.icns" ]; then
    cp "Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi
if [ -f "Resources/AppLogo.png" ]; then
    cp "Resources/AppLogo.png" "${APP_BUNDLE}/Contents/Resources/AppLogo.png"
    sips -Z 84 "${APP_BUNDLE}/Contents/Resources/AppLogo.png" >/dev/null 2>&1 || true
fi

echo "🔨 main.swift compile කරමින්..."
swiftc -O main.swift -o "$EXECUTABLE_PATH"
strip -x "$EXECUTABLE_PATH"

echo "📝 Info.plist සකසමින්..."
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
    <string>${APP_VERSION}</string>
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

echo "✍️  App bundle sign කරමින්..."
codesign --force --deep --sign - --identifier "com.local.hipinger" "$APP_BUNDLE"

touch "$APP_BUNDLE"
echo "✅ Build එක සාර්ථකයි! ${APP_BUNDLE} open කරමින්..."
open "$APP_BUNDLE"