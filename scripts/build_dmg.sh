#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Step 1: Building optimized release binary..."
cargo build --release

echo "==> Step 2: Packaging .app bundle..."
bash scripts/package_swiftui_app.sh

APP_DIR="target/release/CognitiveMediator.app"
if [ ! -d "$APP_DIR" ]; then
    echo "Error: App bundle not found at $APP_DIR"
    exit 1
fi

DMG_NAME="CognitiveMediator.dmg"
DMG_PATH="target/release/$DMG_NAME"
STAGING_DIR="$(mktemp -d -t cm_dmg_staging_XXXXXX)"

cleanup() {
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

echo "==> Step 3: Preparing staging directory for DMG ($STAGING_DIR)..."
cp -R "$APP_DIR" "$STAGING_DIR/"
ln -s /Applications "$STAGING_DIR/Applications"

echo "==> Step 4: Generating compressed disk image ($DMG_NAME)..."
rm -f "$DMG_PATH" "$DMG_NAME"

hdiutil create \
    -volname "Cognitive Mediator" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

# Also symlink or copy to root for quick access
cp "$DMG_PATH" "$ROOT_DIR/$DMG_NAME"

echo "==> Successfully created DMG installer:"
echo "    - Target location: $DMG_PATH"
echo "    - Root shortcut:   $ROOT_DIR/$DMG_NAME"
ls -lh "$ROOT_DIR/$DMG_NAME"
