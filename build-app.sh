#!/bin/sh
# Usage: ./build-app.sh
# Builds build/Awake.app from the Swift package.
set -e
cd "$(dirname "$0")"
swift build -c release
app=build/Awake.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/Awake "$app/Contents/MacOS/Awake"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Awake</string>
    <key>CFBundleIdentifier</key><string>local.awake</string>
    <key>CFBundleName</key><string>Awake</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
EOF
codesign --force --sign - "$app"
echo "Built $app"
