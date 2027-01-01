# Sourced by simulator.sh: builds the Mac's engine, finds your iPhone and lets the app
# reach the engine over the tailnet.
derived="$HOME/Library/Developer/Xcode/DerivedData/auto-chat-sim"
scratch="$HOME/Library/Caches/auto-chat-swift/mac"
engine="$scratch/debug/autochat-engine"
port=8765 # Wire.port
tls_port=8766 # where this Mac takes the TLS off
run= share= tls=
# This Mac's key for using the iPhone without its cable, made by `simulator.sh pair`.
pairing="$HOME/Library/Application Support/auto-chat/iphone-pairing.plist"

build_engine() {
    # The engine seals with the same secret as the app. Copied, because a disk may not take links.
    cp Shared/Secret.swift Mac/Sources/autochat-engine/Secret.swift
    xcrun swift build --package-path Mac --scratch-path "$scratch" --quiet
}

build_ask() {
    mkdir -p "$derived"
    secret=Shared/Secret.swift
    if [ ! -f "$secret" ]; then
        # A fresh checkout asking another Mac: that one's secret comes in AUTOCHAT_CODE.
        secret="$derived/Secret.swift"
        echo 'enum Secret { static let value = "" }' >"$secret"
    fi
    xcrun --sdk macosx swiftc -parse-as-library -o "$derived/ask" \
        Core/Sources/Core/*.swift "$secret" scripts/ask.swift
}

export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HOME/Library/Caches/auto-chat-cargo}"

# The helper that touches the simulated iPhone and reads its screen. Sets sim_helper.
build_sim_helper() {
    command -v cargo >/dev/null || { echo "No Rust, which the simulated iPhone needs. See README."; exit 1; }
    cargo build --quiet --release --manifest-path Sim/Cargo.toml
    sim_helper="$CARGO_TARGET_DIR/release/sim"
}

# The helper that speaks Apple's remote control to a real iPhone. Sets helper.
build_helper() {
    command -v cargo >/dev/null || { echo "No Rust, so no real iPhone. See README."; return 1; }
    cargo build --quiet --release --manifest-path Phone/Cargo.toml ||
        { echo "Could not build the iPhone helper."; return 1; }
    helper="$CARGO_TARGET_DIR/release/phone"
}

# The one iPhone on a cable, or nothing: with two it does not guess which one to take over.
cabled_iphone() {
    "$helper" list |
        python3 -I -c 'import json, sys; d = json.load(sys.stdin)["devices"]; print(d[0]["udid"] if len(d) == 1 else "")'
}

# Once, with the cable in: the iPhone trusts a key of this Mac's own, for use without it.
pair_iphone() {
    build_helper || return 1
    [ -n "${UDID:-}" ] || UDID=$(cabled_iphone)
    [ -n "$UDID" ] || { echo "Plug your iPhone in (only that one), unlock it and try again."; return 1; }
    mkdir -p "$(dirname "$pairing")"
    chmod 700 "$(dirname "$pairing")"
    "$helper" pair "$UDID" "$pairing"
    echo "Saved in $pairing. Delete that file to stop using it."
}

# Your own iPhone can be operated too (iOS 27 or later, Developer Mode): over its cable,
# or once paired, without it over the tailnet. Sets UDID, helper, PHONE_ADDRESS and
# PHONE_PAIRING; without an iPhone, or without Rust, only the simulated one is used.
find_iphone() {
    build_helper || return 1
    export PHONE_PAIRING="$pairing"
    [ -f "$pairing" ] || echo "To use your iPhone without its cable too, run once: sh scripts/simulator.sh pair"
    # With two devices plugged in it does not guess which one to take over.
    if [ -z "${UDID:-}" ]; then
        UDID=$(cabled_iphone)
        # Remembered, so that the cable can stay out from then on.
        if [ -n "$UDID" ]; then echo "$UDID" >"$derived/iphone.udid"
        else UDID=$(cat "$derived/iphone.udid" 2>/dev/null || true); fi
    fi
    [ -n "$UDID" ] || { echo "Plug your iPhone in once (only that one), or set UDID. Using the simulated one only."; return 1; }
    # Where the helper looks when the cable is out. Exported, so the engine's helper has it.
    [ -n "${PHONE_ADDRESS:-}" ] || PHONE_ADDRESS=$("$tailscale" status --json | python3 -I -c '
import json, sys
phones = [p for p in (json.load(sys.stdin).get("Peer") or {}).values() if p.get("OS") == "iOS"]
online = [p for p in phones if p.get("Online")]
pick = online if len(online) == 1 else phones
print(pick[0]["TailscaleIPs"][0] if len(pick) == 1 else "")')
    export PHONE_ADDRESS
    # The developer image is gone after the phone restarts, and DDI_DIR puts it back.
    if [ -n "${DDI_DIR:-}" ] && ! "$helper" mount "$UDID" "$DDI_DIR" >"$derived/mount.log" 2>&1; then
        echo "Could not load the developer image, so only the simulated iPhone:"
        cat "$derived/mount.log"
        return 1
    fi
}

find_tailscale() {
    # The app's own binary first: `tailscale` on the PATH can be a wrapper script, and
    # stopping that would leave the sharing behind it running.
    tailscale=/Applications/Tailscale.app/Contents/MacOS/Tailscale
    [ -x "$tailscale" ] || tailscale=$(command -v tailscale || echo tailscale)
    "$tailscale" status >/dev/null 2>&1 || { echo "Tailscale isn't running on this Mac. Install it, sign in, and try again."; exit 1; }
}

stop_all() {
    for pid in $run $share $tls; do kill "$pid" 2>/dev/null || true; done
}

# The engine has to be listening before Tailscale shares its port: the other way
# round, the engine finds the port taken.
await_engine() {
    until curl -s -o /dev/null "http://127.0.0.1:$port/"; do
        kill -0 "$run" 2>/dev/null || return 1
        sleep 1
    done
    sleep 1
    kill -0 "$run" 2>/dev/null
}

share_over_tailnet() {
    mkdir -p "$derived"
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
    echo "== On your iPhone: auto-chat > Settings > Your Mac"
    echo "   Address: $address"
    echo "   Code:    $(sed -n 's/.*value = "\(.*\)".*/\1/p' Shared/Secret.swift)"
    echo "   Keep the code to yourself: with it, anyone on your tailnet can give this Mac tasks."
}
