#!/usr/bin/env bash
# usage: scripts/screenshots.sh <mac-desktop.png> <out-dir> [scene...]
# Captures the app's demo scenes on a booted iPad simulator. Rotate the simulator to landscape first.
# The desktop picture should be 4:3 so it fills a 13-inch iPad.
set -euo pipefail
cd "$(dirname "$0")/.."
[ $# -ge 2 ] || { sed -n 2,4p "$0"; exit 1; }
IMG="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; OUT="$2"; shift 2
[ $# -gt 0 ] || set -- desktop controls menu keyboard dictation dropbox guide
DEVICE="${DEVICE:-iPad Air 13-inch (M4)}"
xcodebuild -project "MacMirroring.xcodeproj" -scheme MacMirroring -configuration Debug \
  -destination "platform=iOS Simulator,name=$DEVICE" -derivedDataPath build/demo -quiet build
xcrun simctl boot "$DEVICE" 2>/dev/null || true
xcrun simctl bootstatus "$DEVICE" -b >/dev/null
xcrun simctl install "$DEVICE" build/demo/Build/Products/Debug-iphonesimulator/MacMirroring.app
xcrun simctl privacy "$DEVICE" grant microphone com.macmirroring.app
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3
mkdir -p "$OUT"
for scene in "$@"; do
  xcrun simctl terminate "$DEVICE" com.macmirroring.app >/dev/null 2>&1 || true
  xcrun simctl launch "$DEVICE" com.macmirroring.app --demo "$scene" --demo-desktop "$IMG" -WelcomeSeenV1 YES >/dev/null
  sleep 6
  xcrun simctl io "$DEVICE" screenshot "$OUT/ipad-$scene.png" >/dev/null 2>&1
  echo "$OUT/ipad-$scene.png"
done
