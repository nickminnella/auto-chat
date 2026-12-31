#!/bin/sh
# Puts the engine inside auto-chat, so the iPhone has one app. The engine is built
# as a UI test bundle; auto-chat loads it and runs it itself.
#
#     embed-engine.sh path/to/Debug-iphoneos
set -eu
products=${1:?usage: embed-engine.sh <build products folder>}
app="$products/auto-chat.app"
tests="$products/AutoEngine-Runner.app/PlugIns/AutoEngine.xctest"
[ -d "$app" ] || { echo "error: $app not found"; exit 1; }
[ -d "$tests" ] || { echo "error: $tests not found"; exit 1; }

identity=$(codesign -dvv "$app" 2>&1 | sed -n 's/^Authority=//p' | head -1)
entitlements=$(mktemp)
trap 'rm -f "$entitlements"' EXIT
codesign -d --entitlements - --xml "$app" >"$entitlements" 2>/dev/null

rm -rf "$app/PlugIns/AutoEngine.xctest"
mkdir -p "$app/PlugIns"
cp -R "$tests" "$app/PlugIns/"
codesign --force --sign "${identity:--}" "$app/PlugIns/AutoEngine.xctest"
# The app is sealed again around what was added.
codesign --force --sign "${identity:--}" --entitlements "$entitlements" --generate-entitlement-der "$app"
codesign --verify --deep "$app"
