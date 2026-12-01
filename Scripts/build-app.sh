#!/usr/bin/env bash
# Builds build/Kaimara.app from the Swift package (release configuration).
#   Scripts/build-app.sh          # build
#   Scripts/build-app.sh --open   # build and launch
set -euo pipefail
cd "$(dirname "$0")/.."
# Full Xcode is needed for SwiftUI/AppKit SDKs; use it without changing xcode-select.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
swift build -c release --product Kaimara
BIN="$(swift build -c release --show-bin-path)"
APP=build/Kaimara.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Kaimara" "$APP/Contents/MacOS/Kaimara"
strip -x "$APP/Contents/MacOS/Kaimara"   # drop local symbols; keeps the bundle small
# SwiftPM resource bundles (theme data files) live next to the executable's resources.
for b in "$BIN"/*.bundle; do [[ -e "$b" ]] && cp -R "$b" "$APP/Contents/Resources/"; done
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
VERSION="$(git describe --tags --always 2>/dev/null || echo 0.1)"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Kaimara</string>
  <key>CFBundleDisplayName</key><string>Kaimara</string>
  <key>CFBundleIdentifier</key><string>dev.kaimara.editor</string>
  <key>CFBundleExecutable</key><string>Kaimara</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSSupportsAutomaticTermination</key><false/>
</dict>
</plist>
PLIST
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $APP ($(du -sh "$APP" | cut -f1))"
if [[ "${1:-}" == "--open" ]]; then open "$APP"; fi
