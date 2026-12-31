#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="${OUT_APP:-$ROOT_DIR/PadLink.app}"
CODESIGN_ID="${CODESIGN_IDENTITY:-}"

DEPLOY_TARGET=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --deploy)
            DEPLOY_TARGET="${2:-}"
            shift 2
            ;;
        -h|--help)
            cat << 'EOF'
Usage: ./build.sh [--deploy user@pad-ip]

Environment variables:
  CODESIGN_IDENTITY   Code signing identity (e.g. "Rikka CodeSign" or "-" for ad-hoc).
                      If unset, uses "Rikka CodeSign" if present in keychain, else "-".
  OUT_APP             Output .app bundle path (default: ./PadLink.app).
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

if [[ -z "$CODESIGN_ID" ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -q '"Rikka CodeSign"'; then
        CODESIGN_ID="Rikka CodeSign"
    else
        CODESIGN_ID="-"
    fi
fi

echo "==> Creating app bundle: $APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$ROOT_DIR/assets/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
if [[ -f "$ROOT_DIR/assets/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

echo "==> Compiling PadLink (arm64)..."
clang -fobjc-arc -O2 -Wall -Wextra -Wno-deprecated-declarations -arch arm64 \
    "$ROOT_DIR/PadLinkApp.m" \
    "$ROOT_DIR/PadTouchKeyboard.m" \
    "$ROOT_DIR/PadUSBShare.m" \
    -framework Cocoa \
    -framework ApplicationServices \
    -framework Carbon \
    -framework IOKit \
    -framework QuartzCore \
    -o "$APP_BUNDLE/Contents/MacOS/PadLink"

echo "==> Signing with identity: $CODESIGN_ID"
codesign -f -s "$CODESIGN_ID" --deep "$APP_BUNDLE"
codesign -v --deep --strict "$APP_BUNDLE"
echo "==> Build OK: $APP_BUNDLE"

if [[ -n "$DEPLOY_TARGET" ]]; then
    echo "==> Deploying to Pad ($DEPLOY_TARGET)..."
    TMP_TGZ="$(mktemp /tmp/padlink-XXXXXX.tgz)"
    trap 'rm -f "$TMP_TGZ"' EXIT
    COPYFILE_DISABLE=1 tar -C "$(dirname "$APP_BUNDLE")" -czf "$TMP_TGZ" "$(basename "$APP_BUNDLE")"
    ssh -o ConnectTimeout=5 "$DEPLOY_TARGET" \
        'mkdir -p ~/Library/LaunchAgents && launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/com.rikkacode.padlink.plist 2>/dev/null || true; pkill -x PadLink 2>/dev/null || true; rm -rf /Applications/PadLink.app'
    scp -q "$ROOT_DIR/assets/com.rikkacode.padlink.plist" "$DEPLOY_TARGET:~/Library/LaunchAgents/com.rikkacode.padlink.plist"
    cat "$TMP_TGZ" | ssh -o ConnectTimeout=5 "$DEPLOY_TARGET" \
        'tar -C /Applications -xzf - && codesign -v --deep --strict /Applications/PadLink.app && : > /tmp/padlink-pad.log && launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.rikkacode.padlink.plist'
    echo "==> Deployed and restarted PadLink on $DEPLOY_TARGET"
fi
