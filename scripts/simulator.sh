#!/bin/sh
# Background mode: auto-chat on a simulated iPhone on this Mac, so tasks run
# while you use your phone and your other Mac apps. The simulator stays hidden
# until you ask to see it. It has Apple's apps (Safari, Maps, Settings...) and
# none of your downloaded apps, accounts or data.
#
#   scripts/simulator.sh start        leave it running; Ctrl-C shuts it down
#   scripts/simulator.sh remote       the same, and reachable over your tailnet
#   scripts/simulator.sh ask "..."    give it a task, from another Terminal
#   scripts/simulator.sh show         watch it (hide with Cmd-H)
#
# With `remote`, pick "My Mac" in auto-chat's settings on your iPhone and type in
# the address and code it prints. Tasks then run here, and the iPhone's screen is
# left alone. From another Mac: AUTOCHAT_HOST and AUTOCHAT_CODE, then `ask`.
# Tailscale must be running on both ends. It is shared with your tailnet only,
# and only while this script runs.
#
# The API key is read from ANTHROPIC_API_KEY, or asked for. For another
# provider set AUTOCHAT_PROVIDER to openai or openrouter, and OPENAI_API_KEY or
# OPENROUTER_API_KEY. AUTOCHAT_MODEL picks the model.
set -eu
cd "$(dirname "$0")/.."
. scripts/xcode.sh
derived="$HOME/Library/Developer/Xcode/DerivedData/auto-chat-sim"
port=8765 # Wire.port
tls_port=8766 # where this Mac takes the TLS off
build_ask() {
    secret=Shared/Secret.swift
    if [ ! -f "$secret" ]; then
        # A fresh checkout asking another Mac: that one's secret comes in AUTOCHAT_CODE.
        secret="$derived/Secret.swift"
        echo 'enum Secret { static let value = "" }' >"$secret"
    fi
    xcrun --sdk macosx swiftc -parse-as-library -o "$derived/ask" \
        Core/Sources/Core/*.swift "$secret" scripts/ask.swift
}

case ${1:-} in
start|remote)
    mode=$1
    if [ "$mode" = remote ]; then
        # The app's own binary first: `tailscale` on the PATH can be a wrapper script, and
        # stopping that would leave the sharing behind it running.
        tailscale=/Applications/Tailscale.app/Contents/MacOS/Tailscale
        [ -x "$tailscale" ] || tailscale=$(command -v tailscale || echo tailscale)
        "$tailscale" status >/dev/null 2>&1 || { echo "Tailscale isn't running on this Mac. Install it, sign in, and try again."; exit 1; }
    fi
    sh scripts/prepare.sh
    [ -f Bridge/lib/iphonesimulator/libbridge.a ] || sh scripts/build-bridge.sh
    # A simulator of our own, made on first use, so others are left alone.
    id=$(xcrun simctl list devices available | sed -n 's/^ *auto-chat (\([0-9A-F-]*\)).*/\1/p' | head -1)
    [ -n "$id" ] || id=$(xcrun simctl create auto-chat com.apple.CoreSimulator.SimDeviceType.iPhone-16)
    share= tls=
    trap 'for pid in $share $tls; do kill "$pid" 2>/dev/null || true; done; xcrun simctl shutdown "$id" >/dev/null 2>&1 || true' EXIT
    trap 'exit 130' INT TERM HUP
    echo "== Starting the simulator (the first time takes a few minutes)"
    xcrun simctl boot "$id" 2>/dev/null || true
    xcrun simctl bootstatus "$id" >/dev/null
    echo "== Building"
    build() {
        xcodebuild "$@" -project auto-chat.xcodeproj -scheme auto-chat \
            -destination "id=$id" -derivedDataPath "$derived"
    }
    build build-for-testing -quiet
    xcrun simctl install "$id" "$derived/Build/Products/Debug-iphonesimulator/auto-chat.app"
    build_ask
    if [ "$mode" = remote ]; then
        address=$("$tailscale" ip -4 | head -1)
        # This Mac's own certificate, made once, and again if its address changes. auto-chat
        # takes it as it is: the shared secret is what says who is there.
        openssl x509 -in "$derived/tls.crt" -noout -text 2>/dev/null | grep -qF "IP Address:$address" ||
            (umask 077; openssl req -x509 -newkey rsa:2048 -nodes -days 800 -subj /CN=auto-chat \
                -addext "subjectAltName=IP:$address" -addext "extendedKeyUsage=serverAuth" \
                -keyout "$derived/tls.key" -out "$derived/tls.crt" 2>/dev/null)
        python3 -I scripts/tls.py "$derived/tls.crt" "$derived/tls.key" $tls_port $port >"$derived/tls.log" 2>&1 &
        tls=$!
        # In the foreground of its own process, so sharing ends when this script does.
        # Raw TCP on a port of our own: whatever else this Mac serves is left alone.
        "$tailscale" serve --tcp=$port tcp://127.0.0.1:$tls_port >"$derived/tailscale.log" 2>&1 &
        share=$!
        sleep 2
        kill -0 "$share" 2>/dev/null || { echo "Tailscale could not share port $port:"; cat "$derived/tailscale.log"; exit 1; }
        kill -0 "$tls" 2>/dev/null || { echo "Could not start TLS on port $tls_port:"; cat "$derived/tls.log"; exit 1; }
        # A closed or idle Mac can't answer.
        caffeinate -is -w $$ &
        echo "== On your iPhone: auto-chat > Settings > My Mac"
        echo "   Address: $address"
        echo "   Code:    $(sed -n 's/.*value = "\(.*\)".*/\1/p' Shared/Secret.swift)"
        echo "   Keep the code to yourself: with it, anyone on your tailnet can give this Mac tasks."
    fi
    echo "== Starting the engine, ready in about a minute. Then, in another Terminal: sh scripts/simulator.sh ask \"your task\""
    build test-without-building -parallel-testing-enabled NO >"$derived/engine.log" 2>&1 ||
        { echo "The engine stopped. See $derived/engine.log"; exit 1; }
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
    echo "usage: sh scripts/simulator.sh start | remote | ask \"task\" | show"
    exit 2
    ;;
esac
