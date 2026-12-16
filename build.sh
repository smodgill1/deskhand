#!/bin/zsh
# Builds Deskhand.app, runs its self-test, installs it to /Applications and opens it.
set -e
cd "$(dirname "$0")"
APP=build/Deskhand.app
VERSION=$(git rev-parse --short HEAD 2>/dev/null || echo dev) # shown in the menu, so you can match it to GitHub
rm -rf build && mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp Deskhand.icns $APP/Contents/Resources/
swiftc -swift-version 5 -O -target arm64-apple-macos14.0 -F /System/Library/PrivateFrameworks -framework SkyLight main.swift -o $APP/Contents/MacOS/Deskhand
$APP/Contents/MacOS/Deskhand --selftest
cat > $APP/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.deskhand</string>
<key>CFBundleName</key><string>Deskhand</string>
<key>CFBundleIconFile</key><string>Deskhand</string>
<key>CFBundleExecutable</key><string>Deskhand</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.1</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
# A stable local certificate keeps macOS permissions across rebuilds; fall back to ad-hoc if it's missing.
if security find-identity -p codesigning | grep -q "Deskhand Local Signing"; then SIGN="Deskhand Local Signing"; else SIGN=-; fi
xattr -cr $APP # copied files can carry Finder tags, which codesign rejects
codesign --force --sign "$SIGN" $APP
pkill -x Deskhand || true
while pgrep -x Deskhand >/dev/null; do sleep 0.1; done # open fails (-600) if the old copy is still quitting
rm -rf /Applications/Deskhand.app && cp -R $APP /Applications/
open /Applications/Deskhand.app
echo "installed /Applications/Deskhand.app"
