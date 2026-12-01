#!/usr/bin/env bash
# Opens a fresh profile of the built app, "Kaimara (fresh)": its own settings,
# API keys, conversations and CLI sign-ins (Claude Code, Codex), all wiped on
# every run, so it starts as a new install would: no folder open, nothing
# signed in. The everyday Kaimara and its sign-ins are not touched.
#   Scripts/fresh-app.sh [name]     (default name: fresh)
set -euo pipefail
cd "$(dirname "$0")/.."
NAME="${1:-fresh}"
[[ "$NAME" =~ ^[a-z0-9-]+$ ]] || { echo "use a name of lowercase letters, digits and -"; exit 1; }
SRC=build/Kaimara.app
DST="build/Kaimara ($NAME).app"
ID="dev.kaimara.editor.$NAME"
SUPPORT="$HOME/Library/Application Support/Kaimara ($NAME)"
[[ -d "$SRC" ]] || { echo "run Scripts/build-app.sh first"; exit 1; }

# Quit a running copy of this profile (only this one).
osascript -e "tell application id \"$ID\" to quit" >/dev/null 2>&1 || true
sleep 0.5

rm -rf "$DST"
cp -R "$SRC" "$DST"
PL="$DST/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" "$PL"
/usr/libexec/PlistBuddy -c "Set :CFBundleName Kaimara ($NAME)" -c "Set :CFBundleDisplayName Kaimara ($NAME)" "$PL" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleName string Kaimara ($NAME)" "$PL"
codesign --force --deep -s - "$DST" >/dev/null 2>&1 || true

# Wipe this profile's state: settings, keys, conversations, CLI sign-ins.
if command -v claude >/dev/null && [[ -d "$SUPPORT/cli/claude" ]]; then
  CLAUDE_CONFIG_DIR="$SUPPORT/cli/claude" claude auth logout >/dev/null 2>&1 || true
fi
if command -v codex >/dev/null && [[ -d "$SUPPORT/cli/codex" ]]; then
  CODEX_HOME="$SUPPORT/cli/codex" codex logout >/dev/null 2>&1 || true
fi
defaults delete "$ID" >/dev/null 2>&1 || true
rm -rf "$SUPPORT"
while security delete-generic-password -s "dev.kaimara.api-keys.$NAME" >/dev/null 2>&1; do :; done

open -n "$DST"
echo "Opened $DST"
