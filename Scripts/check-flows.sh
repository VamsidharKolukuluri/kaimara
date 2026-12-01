#!/usr/bin/env bash
# End-to-end check of the main flows in the built app, against a throwaway
# git repository: open + type + save, status + stage + commit, and an offline
# agent turn with checkpoint, review and rewind. Prints PASS/FAIL per step.
set -euo pipefail
cd "$(dirname "$0")/.."
BIN=build/Kaimara.app/Contents/MacOS/Kaimara
[[ -x "$BIN" ]] || { echo "run Scripts/build-app.sh first"; exit 1; }
REPO="$(mktemp -d /tmp/kaimara-flows.XXXXXX)"
trap 'rm -rf "$REPO"' EXIT
git -C "$REPO" init -q -b main
git -C "$REPO" config user.name "Kaimara Check"; git -C "$REPO" config user.email "check@example.com"
printf '# Demo\n\nA scratch project.\n' > "$REPO/README.md"
printf 'print("hello")\n' > "$REPO/main.swift"
printf 'scratch.txt\n' > "$REPO/.gitignore"; echo "ignored" > "$REPO/scratch.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "initial"
KAIMARA_BENCH=flows KAIMARA_OPEN="$REPO" "$BIN" 2>/dev/null
