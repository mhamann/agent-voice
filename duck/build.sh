#!/bin/bash
# Build the Core Audio helpers into OUT_DIR (default: ./build):
#   AgentVoiceDuck.app  ducks other audio while an alert plays (needs System Audio Recording)
#   mic-users           lists apps capturing the microphone (meeting detection)
# Needs Xcode command line tools and macOS 14.2+.
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-$SRC/build}"
APP="$OUT/AgentVoiceDuck.app"

mkdir -p "$APP/Contents/MacOS"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
xcrun swiftc -O -swift-version 5 "$SRC/main.swift" -o "$APP/Contents/MacOS/agent-duck"
# Ad-hoc signature with a stable identifier so the TCC grant sticks to the app.
codesign --force --sign - --identifier local.agent-voice.duck "$APP"
xcrun swiftc -O "$SRC/mic-users.swift" -o "$OUT/mic-users"
echo "built $APP and $OUT/mic-users"
