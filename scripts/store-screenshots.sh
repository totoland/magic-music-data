#!/usr/bin/env bash
# Takes the App Store screenshots for the 13" iPad (2064×2752) from the synthesized demo library,
# never from a real setlist. Needs Xcode with an iPad simulator, and a generated NeonCue.xcodeproj.
#
#   scripts/store-screenshots.sh [output folder, default build/screenshots]
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-build/screenshots}"
bundle=com.totoland.magicmusic
mkdir -p "$out" build

udid="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = [d for group in json.load(sys.stdin)["devices"].values() for d in group]
match = [d["udid"] for d in devices if d["name"].startswith("iPad Pro 13-inch")]
print(match[-1] if match else "")')"
[[ -n "$udid" ]] || { echo "No iPad Pro 13-inch simulator installed" >&2; exit 1; }

xcodebuild -project NeonCue.xcodeproj -scheme NeonCue -configuration Debug \
  -destination "platform=iOS Simulator,id=$udid" -derivedDataPath build/dd-sim build 2>&1 \
  | grep -E "error:|BUILD" | sort -u
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl uninstall "$udid" "$bundle" 2>/dev/null || true
xcrun simctl install "$udid" build/dd-sim/Build/Products/Debug-iphonesimulator/MIXZA.app

shot() { # name, wait seconds, launch arguments…
  local name="$1" wait="$2"; shift 2
  xcrun simctl terminate "$udid" "$bundle" 2>/dev/null || true
  xcrun simctl launch "$udid" "$bundle" "$@" >/dev/null
  sleep "$wait"
  xcrun simctl io "$udid" screenshot --type=png "$out/$name.png" >/dev/null 2>&1
  # App Store Connect refuses screenshots with an alpha channel, and simctl's PNGs have one.
  sips -s format jpeg -s formatOptions 95 "$out/$name.png" --out "$out/$name.jpg" >/dev/null
  rm "$out/$name.png"
  echo "✔ $name"
}

# First run, before anything is imported: for checking, not for the store page.
shot check-empty 12
shot check-demo-song 25 -debugDemoSong YES
shot check-about 6 -debugAbout YES

# The store set uses the four-song demo library.
xcrun simctl terminate "$udid" "$bundle" 2>/dev/null || true
swiftc -O scripts/seed-demo-library.swift -o build/seed-demo
data="$(xcrun simctl get_app_container "$udid" "$bundle" data)"
build/seed-demo "$data/Library/Application Support/NeonCue"
shot 1-performance 12 -debugStemLevels NO
shot 2-stem-levels 6 -debugStemLevels YES -debugStemGain 3 -debugToggleStem 3
shot 3-edit-mode 6 -debugEditMode YES -debugStemLevels NO
shot 4-zoom 6 -debugZoom 8 -debugZoomAt 52 -debugStemLevels NO
shot 5-output-routing 6 -debugOutputSheet YES
