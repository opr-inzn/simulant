#!/bin/sh
# Usage: ./build-app.sh
# Builds build/Awake.app from the Swift package, copies it to /Applications,
# and opens it again if it was running.
set -e
cd "$(dirname "$0")"
swift build -c release
app=build/Awake.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/Awake "$app/Contents/MacOS/Awake"
# Compile the Liquid Glass icon (Assets.car) plus an AppIcon.icns fallback. actool needs absolute paths.
xcrun actool "$PWD/AppIcon.icon" --compile "$PWD/$app/Contents/Resources" \
    --platform macosx --minimum-deployment-target 14.0 --app-icon AppIcon \
    --output-partial-info-plist "$(mktemp -d)/icon.plist" >/dev/null
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Awake</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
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

dest=/Applications/Awake.app
was_running=0
if pgrep -u "$(id -u)" -xq Awake; then
    was_running=1
    osascript -e 'quit app id "local.awake"' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -u "$(id -u)" -xq Awake || break; sleep 0.5; done
    pkill -u "$(id -u)" -x Awake || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -u "$(id -u)" -xq Awake || break; sleep 0.5; done
fi
rm -rf "$dest"
ditto "$app" "$dest"
echo "Copied to $dest"
if [ "$was_running" = 1 ]; then
    open "$dest"
    echo "Opened $dest"
fi
