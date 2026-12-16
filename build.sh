#!/bin/zsh
# Builds and signs build/Deskhand.app and runs its self-test. Installs nothing (install.sh does that).
set -e
cd "$(dirname "$0")"
OUT=$HOME/Library/Caches/Deskhand/build # outside Documents: iCloud Drive stamps Finder data on app bundles there, which breaks signing
APP=$OUT/Deskhand.app
FW=$APP/Contents/Frameworks/Sparkle.framework

# Sparkle (the update library), pinned and checked against its published SHA-256.
SPARKLE=2.11.0 SPARKLE_SHA=34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e
if [[ ! -d vendor/Sparkle/Sparkle.framework ]]; then
  rm -rf vendor && mkdir -p vendor/Sparkle
  curl -fsSL -o vendor/Sparkle.tar.xz https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE/Sparkle-$SPARKLE.tar.xz
  echo "$SPARKLE_SHA  vendor/Sparkle.tar.xz" | shasum -a 256 -c -
  tar -xf vendor/Sparkle.tar.xz -C vendor/Sparkle
fi

# Version: VERSION from release.sh, else the latest tag. Build number: commit count, so it always goes up.
VERSION=${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')}
VERSION=${VERSION:-0.0.0}
BUILD=$(git rev-list --count HEAD)

rm -rf $OUT && ln -sfn $OUT build && mkdir -p $APP/Contents/MacOS $APP/Contents/Resources $APP/Contents/Frameworks
cp Deskhand.icns $APP/Contents/Resources/ && cp vendor/Sparkle/LICENSE $APP/Contents/Resources/Sparkle-LICENSE # Sparkle's MIT licence must ship with it
ditto vendor/Sparkle/Sparkle.framework $FW
rm -rf $FW/XPCServices $FW/Versions/B/XPCServices # only sandboxed apps need these
swiftc -swift-version 5 -O -target arm64-apple-macos14.0 -F /System/Library/PrivateFrameworks -framework SkyLight \
  -F vendor/Sparkle -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  main.swift -o $APP/Contents/MacOS/Deskhand
$APP/Contents/MacOS/Deskhand --selftest
cat > $APP/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.smodgill1.deskhand</string>
<key>CFBundleName</key><string>Deskhand</string>
<key>CFBundleIconFile</key><string>Deskhand</string>
<key>CFBundleExecutable</key><string>Deskhand</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>SUFeedURL</key><string>https://github.com/smodgill1/deskhand/releases/latest/download/appcast.xml</string>
<key>SUPublicEDKey</key><string>bFBZ1WbnDxRdzeW1QYEGrQdn2DP+S+aCFcvw+D/OVFU=</string>
<key>SUEnableAutomaticChecks</key><true/>
</dict></plist>
PLIST

# Sign with Developer ID when it's in the keychain (needed to share the app), else the local certificate
# (keeps permissions across rebuilds on your own Mac), else ad hoc.
IDS=$(security find-identity -p codesigning)
if SIGN=$(echo "$IDS" | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"') && [[ -n $SIGN ]]; then
  OPTS=(--options runtime --timestamp) # hardened runtime + timestamp: Apple's notarization requires both
elif echo "$IDS" | grep -q "Deskhand Local Signing"; then SIGN="Deskhand Local Signing"; OPTS=()
else SIGN=-; OPTS=(); fi
xattr -crs $APP # -s: Sparkle's symlinks carry Finder data too, which codesign rejects
for f in $FW/Versions/B/Autoupdate $FW/Versions/B/Updater.app $FW $APP; do codesign --force $OPTS --sign "$SIGN" $f; done
echo "built $APP $VERSION ($BUILD), signed: $SIGN"
