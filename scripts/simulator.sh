#!/bin/sh
# Background mode: auto-chat on a simulated iPhone on this Mac, so tasks run
# while you use your phone and your other Mac apps. The simulator stays hidden
# until you ask to see it. It has Apple's apps (Safari, Maps, Settings...) and
# none of your downloaded apps, accounts or data. The engine that drives it runs
# on this Mac (Mac/).
#
#   scripts/simulator.sh start        leave it running; Ctrl-C shuts it down
#   scripts/simulator.sh remote       the same, and reachable over your tailnet
#   scripts/simulator.sh ask "..."    give it a task, from another Terminal
#   scripts/simulator.sh show         watch it (hide with Cmd-H)
#
# With `remote`, type the address and code it prints into auto-chat's settings on
# your iPhone, and choose there where tasks run: on that iPhone, or in the background
# on the simulator, which leaves its screen alone. The iPhone needs its cable, unless
# you have run `pair` once with it; then Tailscale is enough.
# From another Mac: AUTOCHAT_HOST and AUTOCHAT_CODE, then `ask`. Tailscale must be
# running on both ends. It is shared with your tailnet only, and only while this
# script runs. AUTOCHAT_IPHONE=1 makes `ask` use the real iPhone.
# UDID picks the iPhone; DDI_DIR is the "Restore" folder of an Xcode 27 developer
# image, loaded if the phone has none, as after a restart.
#
# The API key is read from ANTHROPIC_API_KEY, or asked for. For another
# provider set AUTOCHAT_PROVIDER to openai or openrouter, and OPENAI_API_KEY or
# OPENROUTER_API_KEY. AUTOCHAT_MODEL picks the model.
set -eu
cd "$(dirname "$0")/.."
. scripts/xcode.sh
. scripts/engine.sh

case ${1:-} in
start|remote)
    mode=$1
    [ "$mode" = remote ] && find_tailscale
    sh scripts/prepare.sh
    # A simulator of our own, made on first use, so others are left alone.
    id=$(xcrun simctl list devices available | sed -n 's/^ *auto-chat (\([0-9A-F-]*\)).*/\1/p' | head -1)
    [ -n "$id" ] || id=$(xcrun simctl create auto-chat com.apple.CoreSimulator.SimDeviceType.iPhone-16)
    trap 'stop_all; xcrun simctl shutdown "$id" >/dev/null 2>&1 || true' EXIT
    trap 'exit 130' INT TERM HUP
    echo "== Starting the simulator (the first time takes a few minutes)"
    xcrun simctl boot "$id" 2>/dev/null || true
    xcrun simctl bootstatus "$id" >/dev/null
    echo "== Building"
    xcodebuild build -quiet -project auto-chat.xcodeproj -scheme auto-chat \
        -destination "id=$id" -derivedDataPath "$derived"
    app="$derived/Build/Products/Debug-iphonesimulator/auto-chat.app"
    xcrun simctl install "$id" "$app"
    build_engine
    build_sim_helper
    build_ask
    stopped() { echo "The engine stopped:"; tail -5 "$derived/engine.log"; exit 1; }
    bundle=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app/Info.plist")
    set -- --simulator "$id" --sim-helper "$sim_helper" --chat "$bundle"
    # From the app on your iPhone, a task can go to that iPhone too.
    if [ "$mode" = remote ] && find_iphone; then set -- "$@" --iphone "$UDID" --helper "$helper"; fi
    "$engine" "$@" >"$derived/engine.log" 2>&1 &
    run=$!
    await_engine || stopped
    grep '^autochat: no iPhone' "$derived/engine.log" || true
    [ "$mode" = remote ] && share_over_tailnet
    echo "== The engine is running. In another Terminal: sh scripts/simulator.sh ask \"your task\""
    wait "$run" || stopped
    ;;
pair)
    pair_iphone
    ;;
ask)
    shift
    if [ -n "${AUTOCHAT_HOST:-}" ] && [ ! -x "$derived/ask" ]; then
        mkdir -p "$derived"
        build_ask
    fi
    [ -x "$derived/ask" ] || { echo "Start it first: sh scripts/simulator.sh start"; exit 1; }
    exec "$derived/ask" "$@"
    ;;
show)
    open -a "$DEVELOPER_DIR/Applications/Simulator.app"
    ;;
*)
    echo "usage: sh scripts/simulator.sh start | remote | ask \"task\" | show | pair"
    exit 2
    ;;
esac
