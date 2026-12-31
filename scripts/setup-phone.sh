#!/bin/sh
# One-time setup, with the iPhone on a USB cable and unlocked. After this the
# phone needs no Mac. Re-run it to install a new build.
#
#   scripts/setup-phone.sh              build, install, pair, copy the developer image
#   scripts/setup-phone.sh --install    build and install only
#
# Environment: DEVELOPER_DIR (Xcode), UDID (which iPhone), DDI_DIR (a folder
# with BuildManifest.plist, i.e. a developer image's "Restore" directory).
# Settings you always want can go in scripts/local.env, which git ignores.
set -eu
cd "$(dirname "$0")/.."
if [ -f scripts/local.env ]; then . scripts/local.env; fi

if [ -z "${DEVELOPER_DIR:-}" ]; then
    DEVELOPER_DIR=$(xcode-select -p)
    case $DEVELOPER_DIR in
        *CommandLineTools*) DEVELOPER_DIR=$(ls -d /Applications/Xcode*.app /Volumes/*/Xcode*.app 2>/dev/null | head -1)/Contents/Developer ;;
    esac
fi
export DEVELOPER_DIR
[ -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ] || { echo "Xcode not found. Set DEVELOPER_DIR."; exit 1; }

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
xcodebuild build-for-testing -project auto-chat.xcodeproj -scheme auto-chat \
    -destination "id=$UDID" -derivedDataPath "$derived" -allowProvisioningUpdates -quiet
products="$derived/Build/Products/Debug-iphoneos"
sh scripts/embed-engine.sh "$products"
bundle=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$products/auto-chat.app/Info.plist")

echo "== Installing"
xcrun devicectl device install app --device "$UDID" "$products/auto-chat.app" >/dev/null
echo "installed auto-chat.app"
# Earlier versions ran the engine as a second app, which would still hold its port.
xcrun devicectl device uninstall app --device "$UDID" "$bundle.engine.xctrunner" >/dev/null 2>&1 || true
copy() { # <file or folder> <path inside the app's container> [bundle id]
    xcrun devicectl device copy to --device "$UDID" --domain-type appDataContainer \
        --domain-identifier "${3:-$bundle}" --source "$1" --destination "$2" >/dev/null
}

# iOS does not tell the engine which apps are installed, so give it the names.
# Without them it cannot open, or type into, an app outside its built-in list.
save_app_names() {
    xcrun devicectl device info apps --device "$UDID" --include-all-apps --json-output "$work/all.json" >/dev/null &&
        python3 -I -c '
import json, sys
apps = json.load(open(sys.argv[1]))["result"]["apps"]
json.dump({a["name"]: a["bundleIdentifier"] for a in apps
           if a.get("name") and not (a.get("hidden") or a.get("internalApp") or a.get("appClip"))},
          open(sys.argv[2], "w"))
' "$work/all.json" "$work/apps.json" &&
        copy "$work/apps.json" Documents/apps.json
}
save_app_names && echo "saved app names" || echo "Could not save the app names; only built-in apps will open by name."
[ "${1:-}" = "--install" ] && exit 0

echo "== Developer image"
if [ -z "${DDI_DIR:-}" ] && [ -f /Library/Developer/DeveloperDiskImages/iOS_DDI.dmg ]; then
    hdiutil attach -nobrowse -readonly -mountpoint "$work/mnt" /Library/Developer/DeveloperDiskImages/iOS_DDI.dmg >/dev/null
    mkdir "$work/restore"; cp -R "$work/mnt/Restore/." "$work/restore/"
    hdiutil detach "$work/mnt" >/dev/null
    DDI_DIR="$work/restore"
fi
manifest="$DDI_DIR/BuildManifest.plist"
[ -f "$manifest" ] || { echo "No developer image found. Set DDI_DIR to a folder with BuildManifest.plist."; exit 1; }
# The whole folder: the phone picks what its iOS needs from the manifest.
copy "$DDI_DIR" Documents/ddi
echo "copied"

echo "== Pairing"
echo "Creating a pairing key so this phone can re-arm itself after a restart."
echo "It grants debugging access to the phone: it is copied into auto-chat and deleted from this Mac."
CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HOME/Library/Caches/auto-chat-cargo}" \
    cargo run --quiet --release --manifest-path Bridge/Cargo.toml --bin pair -- "$work/pairing.plist" "$UDID"
copy "$work/pairing.plist" Documents/pairing.plist
rm -f "$work/pairing.plist"
# Opening the app moves the key to where backups leave it alone.
xcrun devicectl device process launch --terminate-existing --device "$UDID" "$bundle" >/dev/null ||
    echo "Unlock the iPhone and open auto-chat now, so the key is kept out of backups."

echo
echo "Done. On the iPhone:"
echo "  1. Install LocalDevVPN from the App Store (needed only to re-arm after a restart)."
echo "  2. Open auto-chat, add your Claude API key in Settings, and tap Start."
