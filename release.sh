#!/bin/zsh
# Publishes a release that every installed copy picks up through Sparkle:  ./release.sh 1.2.0
# Builds, signs with Developer ID, notarizes with Apple, signs the update, then posts it on GitHub Releases.
# Needs (once): a Developer ID Application certificate in the keychain, and notarization credentials stored with
#   xcrun notarytool store-credentials deskhand-notary --apple-id <you> --team-id <team>
set -e
cd "$(dirname "$0")"
V=${1:?usage: ./release.sh 1.2.0}
[[ -z $(git status --porcelain) ]] || { echo "commit your changes first"; exit 1; }
security find-identity -v -p codesigning | grep -q "Developer ID Application" || { echo "no Developer ID Application certificate"; exit 1; }

VERSION=$V ./build.sh
OUT=build.nosync/release ZIP=build.nosync/release/Deskhand-$V.zip
mkdir -p $OUT
ditto -c -k --keepParent build.nosync/Deskhand.app $ZIP
xcrun notarytool submit $ZIP --keychain-profile deskhand-notary --wait
xcrun stapler staple build.nosync/Deskhand.app # so it opens without warnings even offline
rm $ZIP && ditto -c -k --keepParent build.nosync/Deskhand.app $ZIP
# Signs the zip with the update key in your keychain and writes appcast.xml, the feed installed copies check.
vendor/Sparkle/bin/generate_appcast --download-url-prefix "https://github.com/smodgill1/deskhand/releases/download/v$V/" $OUT

git tag "v$V" && git push origin main "v$V"
gh release create "v$V" $ZIP $OUT/appcast.xml --title "Deskhand $V" --generate-notes
echo "released v$V"
