#!/bin/sh
# Usage: ./build-app.sh [--release]
# Builds build/SImulant.app from the Swift package, copies it to /Applications,
# and opens it again if it was running.
# --release leaves /Applications alone and timestamps the signature, which notarization needs. release.sh uses it.
#
# Signs with the first "Developer ID Application" identity in the keychain, or SIMULANT_SIGN_IDENTITY, or ad hoc when there is none.
set -e
cd "$(dirname "$0")"
release=0
[ "$1" = "--release" ] && release=1

# Updates: the appcast that release.sh publishes with each GitHub release, and the public half of the key that signs them.
# The private half stays in the keychain of whoever publishes releases (generate_keys --account simulant).
feed=https://github.com/opr-inzn/simulant/releases/latest/download/appcast.xml
public_key=pLRIsO0mLTRBrm03IY0UfLqFhQSlLHXNIBW2vE6Y2L0=

# The version is the latest v* tag. The build number counts commits, so it grows with every commit and Sparkle can compare builds.
version=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null | sed 's/^v//')
version=${version:-0.1.0}
build=$(git rev-list --count HEAD)

identity=${SIMULANT_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)}
identity=${identity:--}

arch=$(uname -m)
swift build -c release -Xswiftc -Osize -Xlinker -dead_strip
app=build/SImulant.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp .build/release/SImulant "$app/Contents/MacOS/SImulant"
strip "$app/Contents/MacOS/SImulant"
ditto .build/release/Sparkle.framework "$app/Contents/Frameworks/Sparkle.framework"
# Slim Sparkle for a non-sandboxed, single-arch, English-only app: drop dev headers, sandbox XPC services,
# unused localizations, and other architectures.
sparkle_fw="$app/Contents/Frameworks/Sparkle.framework"
sparkle="$sparkle_fw/Versions/B"
rm -rf "$sparkle/Headers" "$sparkle/PrivateHeaders" "$sparkle/Modules" "$sparkle/XPCServices" \
       "$sparkle_fw/Headers" "$sparkle_fw/PrivateHeaders" "$sparkle_fw/Modules" "$sparkle_fw/XPCServices"
for lproj in "$sparkle/Resources"/*.lproj; do
    [ "$(basename "$lproj")" = "en.lproj" ] || rm -rf "$lproj"
done
for bin in "$sparkle/Sparkle" "$sparkle/Autoupdate" "$sparkle/Updater.app/Contents/MacOS/Updater"; do
    if lipo -info "$bin" 2>/dev/null | grep -q "Architectures in the fat file"; then
        lipo -thin "$arch" "$bin" -output "$bin.thin" && mv "$bin.thin" "$bin"
    fi
done
# Compile the Liquid Glass icon (Assets.car) plus an AppIcon.icns fallback. actool needs absolute paths.
xcrun actool "$PWD/AppIcon.icon" --compile "$PWD/$app/Contents/Resources" \
    --platform macosx --minimum-deployment-target 26.0 --app-icon AppIcon \
    --target-device mac --skip-app-store-deployment --optimization space \
    --output-partial-info-plist "$PWD/$app/icon.plist" >/dev/null
rm "$app/icon.plist"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>SImulant</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>local.simulant</string>
    <key>CFBundleName</key><string>SImulant</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$build</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSUIElement</key><true/>
    <key>SUFeedURL</key><string>$feed</string>
    <key>SUPublicEDKey</key><string>$public_key</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUAutomaticallyUpdate</key><true/>
    <key>SUScheduledCheckInterval</key><integer>21600</integer>
</dict>
</plist>
EOF

# Sparkle's helpers are signed inside out, then the framework, then the app. Hardened runtime is what notarization asks for.
if [ "$identity" = "-" ]; then
    codesign --force --deep --sign - "$app"
else
    flags="--force --options runtime --sign"
    [ "$release" = 1 ] && flags="--timestamp $flags"
    for part in Autoupdate Updater.app; do
        codesign $flags "$identity" "$sparkle/$part"
    done
    codesign $flags "$identity" "$app/Contents/Frameworks/Sparkle.framework"
    codesign $flags "$identity" "$app"
fi
codesign --verify --deep --strict "$app"
echo "Built $app $version ($build), signed by ${identity#Developer ID Application: }"
[ "$release" = 1 ] && exit 0

dest=/Applications/SImulant.app
was_running=0
if pgrep -u "$(id -u)" -xq SImulant; then
    was_running=1
    osascript -e 'quit app id "local.simulant"' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -u "$(id -u)" -xq SImulant || break; sleep 0.5; done
    pkill -u "$(id -u)" -x SImulant || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -u "$(id -u)" -xq SImulant || break; sleep 0.5; done
fi
rm -rf "$dest"
ditto "$app" "$dest"
echo "Copied to $dest"
if [ "$was_running" = 1 ]; then
    open "$dest"
    echo "Opened $dest"
fi
