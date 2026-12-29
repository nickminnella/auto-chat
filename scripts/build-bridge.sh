#!/bin/sh
# Builds the Rust bridge into Bridge/lib, so Xcode itself never needs Rust.
# Run again only after editing Bridge/src.
set -eu
cd "$(dirname "$0")/.."
: "${CARGO_TARGET_DIR:=$HOME/Library/Caches/auto-chat-cargo}"
export CARGO_TARGET_DIR
rustup target add aarch64-apple-ios aarch64-apple-ios-sim >/dev/null
for pair in iphoneos:aarch64-apple-ios iphonesimulator:aarch64-apple-ios-sim; do
    sdk=${pair%:*} target=${pair#*:}
    IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --manifest-path Bridge/Cargo.toml --release --lib --target "$target"
    mkdir -p "Bridge/lib/$sdk"
    cp "$CARGO_TARGET_DIR/$target/release/libbridge.a" "Bridge/lib/$sdk/"
done
