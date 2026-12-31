# Sourced by the other scripts: loads scripts/local.env and finds Xcode.
if [ -f scripts/local.env ]; then . scripts/local.env; fi

if [ -z "${DEVELOPER_DIR:-}" ]; then
    DEVELOPER_DIR=$(xcode-select -p)
    case $DEVELOPER_DIR in
        *CommandLineTools*) DEVELOPER_DIR=$(ls -d /Applications/Xcode*.app /Volumes/*/Xcode*.app 2>/dev/null | head -1)/Contents/Developer ;;
    esac
fi
export DEVELOPER_DIR
[ -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ] || { echo "Xcode not found. Set DEVELOPER_DIR."; exit 1; }
