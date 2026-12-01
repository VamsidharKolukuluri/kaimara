#!/usr/bin/env bash
# Builds, signs and notarizes Cairn for distribution outside the App Store,
# and packs it as build/Cairn-<version>.zip. Needs an Apple Developer account.
#
#   SIGN_ID="Developer ID Application: Your Name (TEAMID)" \
#   NOTARY_PROFILE=cairn-notary \
#   Scripts/release.sh 0.2.0
#
# One-time setup:
#   1. In Xcode › Settings › Accounts, create a "Developer ID Application" certificate.
#   2. Store notarization credentials in the keychain (an app-specific password
#      from appleid.apple.com):
#        xcrun notarytool store-credentials cairn-notary \
#          --apple-id you@example.com --team-id TEAMID --password xxxx-xxxx-xxxx-xxxx
#
# Without SIGN_ID the script stops: an ad-hoc build is what Scripts/build-app.sh makes.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?usage: Scripts/release.sh <version>}"
: "${SIGN_ID:?set SIGN_ID to your Developer ID Application identity (security find-identity -v -p codesigning)}"
: "${NOTARY_PROFILE:?set NOTARY_PROFILE to the name given to xcrun notarytool store-credentials}"
APP=build/Cairn.app
ZIP="build/Cairn-$VERSION.zip"

Scripts/build-app.sh
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"

# The hardened runtime is required for notarization. Cairn needs no
# entitlements: it starts compilers, debuggers and shells as child processes,
# and loads no unsigned code into itself.
# Inside out: resource bundles first, then the app.
find "$APP/Contents/Resources" -name "*.bundle" -maxdepth 1 -print0 | while IFS= read -r -d '' b; do
  codesign --force --timestamp --sign "$SIGN_ID" "$b"
done
codesign --force --timestamp --options runtime --sign "$SIGN_ID" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
# The zip must hold the stapled app.
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
spctl --assess --type execute --verbose=2 "$APP"
echo "Ready to share: $ZIP"
