#!/usr/bin/env bash
# Reproduces the numbers in README "Performance". Needs build/Cairn.app
# (Scripts/build-app.sh). Close other Cairn windows first; results depend on
# machine load, so run it on a quiet machine and repeat.
#
#   Scripts/measure.sh [workspace] [file-in-workspace]
set -euo pipefail
cd "$(dirname "$0")/.."
APP=build/Cairn.app
BIN="$APP/Contents/MacOS/Cairn"
WS="${1:-$PWD}"
FILE="${2:-Sources/EditorCore/SyntaxHighlighter.swift}"
[[ -x "$BIN" ]] || { echo "run Scripts/build-app.sh first"; exit 1; }

echo "== Bundle size"
du -sh "$APP" | cut -f1

echo "== Cold launch to first visible window (5 runs)"
for i in 1 2 3 4 5; do
  CAIRN_LAUNCH_PROBE=1 "$BIN" 2> /tmp/cairn-launch.$$ & pid=$!
  for _ in $(seq 1 50); do grep -q "launch:" /tmp/cairn-launch.$$ 2>/dev/null && break; sleep 0.1; done
  grep "launch:" /tmp/cairn-launch.$$ || echo "no window"
  kill $pid 2>/dev/null; wait $pid 2>/dev/null || true
done
rm -f /tmp/cairn-launch.$$

echo "== Idle CPU and memory: $WS with 3 files open, caret blinking"
FILES="$FILE"
for f in README.md Package.swift; do [[ -f "$WS/$f" ]] && FILES="$FILES,$f"; done
CAIRN_OPEN="$WS" CAIRN_FILES="$FILES" "$BIN" 2>/dev/null & pid=$!
sleep 6
# 30 one-second samples of the process's CPU share (top's first sample is discarded).
top -l 31 -s 1 -pid $pid -stats pid,cpu | awk -v p=$pid '$1==p {n++; if (n>1) {s+=$2; c++}} END {if (c) printf "idle CPU: %.2f%% average over %d s\n", s/c, c; else print "idle CPU: no samples"}'
ps -o rss= -p $pid | awk '{printf "RSS: %.1f MB\n", $1/1024}'
footprint $pid 2>/dev/null | grep -E "phys_footprint:|Footprint" | head -2 || true
kill $pid; wait $pid 2>/dev/null || true

echo "== Typing latency (300 synthetic keystrokes at 25/s)"
CAIRN_LATENCY=1 CAIRN_BENCH=typing CAIRN_OPEN="$WS" CAIRN_FILE="$WS/$FILE" "$BIN" 2>&1 | grep latency | tail -3

if [[ -n "${CAIRN_HISTORY_REPO:-}" ]]; then
  echo "== History pages on $CAIRN_HISTORY_REPO"
  CAIRN_BENCH=history CAIRN_REPO="$CAIRN_HISTORY_REPO" "$BIN" 2>/dev/null
fi
