#!/bin/sh
# Makes the local files that are kept out of git, if they are missing:
#   Shared/Secret.swift     a secret of your own
#   Local/Sources/          where sign-in is checked, empty until set up
#   Config/Local.xcconfig   your Apple team and bundle id prefix
#   Bridge/lib/             the Rust bridge
# TEAM and BUNDLE_PREFIX override what goes into Local.xcconfig.
set -eu
cd "$(dirname "$0")/.."

if [ ! -f Shared/Secret.swift ]; then
    mkdir -p Shared
    cat > Shared/Secret.swift <<EOF
/// The app and the engine seal what they say to each other with this; it is never
/// sent. Made by scripts/prepare.sh and kept out of git.
enum Secret {
    static let value = "$(openssl rand -hex 24)"
}
EOF
    echo "made Shared/Secret.swift"
fi

if [ ! -f Local/Sources/Endpoint.swift ]; then
    mkdir -p Local/Sources
    cat > Local/Sources/Endpoint.swift <<EOF
/// Where sign-in is checked. Empty until it has been set up, and kept out of git.
enum Endpoint {
    static let signIn: [UInt8] = []
    static let signUp: [UInt8] = []
    static let mask: [UInt8] = []
}
EOF
    echo "made Local/Sources/Endpoint.swift (empty: see README, Sign in)"
fi

if [ ! -f Config/Local.xcconfig ]; then
    team=${TEAM:-$(security find-certificate -c "Apple Development" -p 2>/dev/null \
        | openssl x509 -noout -subject -nameopt multiline 2>/dev/null \
        | sed -n 's/.*organizationalUnitName *= *//p')}
    if [ -z "$team" ]; then
        echo "No Apple Development certificate found. Add your Apple ID in Xcode > Settings > Accounts,"
        echo "or run again with TEAM=<your team id>."
        exit 1
    fi
    prefix=${BUNDLE_PREFIX:-dev.autochat.$(echo "$team" | tr '[:upper:]' '[:lower:]')}
    printf 'DEVELOPMENT_TEAM = %s\nBUNDLE_PREFIX = %s\n' "$team" "$prefix" > Config/Local.xcconfig
    echo "made Config/Local.xcconfig (team $team, prefix $prefix)"
fi

[ -f Bridge/lib/iphoneos/libbridge.a ] || sh scripts/build-bridge.sh
