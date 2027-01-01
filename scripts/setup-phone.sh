#!/bin/sh
# Builds auto-chat and installs it, with the iPhone on a USB cable and unlocked.
# Re-run it to install a new build. Then: sh scripts/simulator.sh remote.
#
# Environment: DEVELOPER_DIR (Xcode), UDID (which iPhone).
# Settings you always want can go in scripts/local.env, which git ignores.
set -eu
cd "$(dirname "$0")/.."
. scripts/xcode.sh

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [ -z "${UDID:-}" ]; then
    xcrun devicectl list devices --json-output "$work/devices.json" >/dev/null
    UDID=$(python3 -I -c '
import json, sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    h = d.get("hardwareProperties", {})
    if h.get("deviceType") == "iPhone" and d.get("connectionProperties", {}).get("transportType") == "wired":
        print(h["udid"]); break
' "$work/devices.json")
fi
[ -n "$UDID" ] || { echo "No iPhone on USB. Plug it in, unlock it, and trust this Mac."; exit 1; }

sh scripts/prepare.sh
# A build with no sign-in would have no way past its first screen.
if grep -q 'signIn: \[UInt8\] = \[\]' Local/Sources/Endpoint.swift; then
    echo "Sign-in isn't set up, so the app would have no way in. See README, Sign in."
    exit 1
fi

# Build where the disk supports code signing (an exFAT drive does not).
derived="$HOME/Library/Developer/Xcode/DerivedData/auto-chat-setup"
echo "== Building"
xcodebuild build -project auto-chat.xcodeproj -scheme auto-chat \
    -destination "id=$UDID" -derivedDataPath "$derived" -allowProvisioningUpdates -quiet
products="$derived/Build/Products/Debug-iphoneos"
bundle=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$products/auto-chat.app/Info.plist")

echo "== Installing"
xcrun devicectl device install app --device "$UDID" "$products/auto-chat.app" >/dev/null
echo "installed auto-chat.app"
# Earlier versions ran the engine as a second app, which would still hold its port.
xcrun devicectl device uninstall app --device "$UDID" "$bundle.engine.xctrunner" >/dev/null 2>&1 || true

echo
echo "Done. Run sh scripts/simulator.sh remote on this Mac, then open auto-chat, sign in, add your model's"
echo "API key in Settings, and enter the Mac's address and code there."
