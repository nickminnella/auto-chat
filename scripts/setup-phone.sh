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

# Build where the disk supports code signing (an exFAT drive does not).
derived="$HOME/Library/Developer/Xcode/DerivedData/auto-chat-setup"
echo "== Building"
xcodebuild build-for-testing -project auto-chat.xcodeproj -scheme auto-chat \
    -destination "id=$UDID" -derivedDataPath "$derived" -allowProvisioningUpdates -quiet
products="$derived/Build/Products/Debug-iphoneos"
sh scripts/patch-runner.sh "$products/AutoEngine-Runner.app"
bundle=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$products/auto-chat.app/Info.plist")

echo "== Installing"
for app in auto-chat.app AutoEngine-Runner.app; do
    xcrun devicectl device install app --device "$UDID" "$products/$app" >/dev/null
    echo "installed $app"
done
[ "${1:-}" = "--install" ] && exit 0

copy() { # <file or folder> <path inside the app's container>
    xcrun devicectl device copy to --device "$UDID" --domain-type appDataContainer \
        --domain-identifier "$bundle" --source "$1" --destination "$2" >/dev/null
}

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
