#!/bin/sh
# Xcode writes the test runner's Info.plist from its own template and signs it
# after all build phases, so what the engine needs is added afterwards and the
# app is signed again with the same identity and entitlements.
#
#     patch-runner.sh path/to/AutoEngine-Runner.app
set -eu
app=${1:?usage: patch-runner.sh <Runner.app>}
plist="$app/Info.plist"
[ -f "$plist" ] || { echo "error: $plist not found"; exit 1; }
pb=/usr/libexec/PlistBuddy

# iOS only starts a tapped runner against its own copies of XCTest (in the
# developer image), so the ones Xcode packed in are removed.
rm -rf "$app/Frameworks"

# The test bundle has to carry the runner's id.
tests="$app/PlugIns/AutoEngine.xctest"
runner_id=$($pb -c "Print :CFBundleIdentifier" "$plist")
if [ "$($pb -c "Print :CFBundleIdentifier" "$tests/Info.plist")" != "$runner_id" ]; then
    $pb -c "Set :CFBundleIdentifier $runner_id" "$tests/Info.plist"
    identity=$(codesign -dvv "$app" 2>&1 | sed -n 's/^Authority=//p' | head -1)
    codesign --force --sign "${identity:--}" "$tests"
    resign=yes
fi

# Already patched and still sealed: nothing to do.
if [ -z "${resign:-}" ] && $pb -c "Print :CFBundleURLTypes:0:CFBundleURLSchemes:0" "$plist" 2>/dev/null | grep -qx autochat-engine \
    && codesign --verify "$app" 2>/dev/null; then
    exit 0
fi

# Lets the app start the engine: autochat-engine://start
$pb -c "Delete :CFBundleURLTypes" "$plist" 2>/dev/null || true
$pb -c "Add :CFBundleURLTypes array" "$plist"
$pb -c "Add :CFBundleURLTypes:0 dict" "$plist"
$pb -c "Add :CFBundleURLTypes:0:CFBundleURLName string autochat-engine" "$plist"
$pb -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" "$plist"
$pb -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string autochat-engine" "$plist"

# Keeps spoken replies audible while another app is in front.
$pb -c "Delete :UIBackgroundModes" "$plist" 2>/dev/null || true
$pb -c "Add :UIBackgroundModes array" "$plist"
$pb -c "Add :UIBackgroundModes:0 string continuous" "$plist"
$pb -c "Add :UIBackgroundModes:1 string audio" "$plist"

identity=$(codesign -dvv "$app" 2>&1 | sed -n 's/^Authority=//p' | head -1)
entitlements=$(mktemp)
trap 'rm -f "$entitlements"' EXIT
codesign -d --entitlements - --xml "$app" > "$entitlements" 2>/dev/null || true
if [ -s "$entitlements" ]; then
    codesign --force --sign "${identity:--}" --entitlements "$entitlements" --generate-entitlement-der "$app"
else
    codesign --force --sign "${identity:--}" "$app"
fi
