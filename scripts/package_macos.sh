#!/usr/bin/env bash
# DEPRECATED: Legacy packaging script for the older Rust eframe binary and MLX sidecar scripts.
# For the current macOS SwiftUI app, use: bash scripts/package_swiftui_app.sh
set -euo pipefail

echo "WARNING: scripts/package_macos.sh is deprecated. Use scripts/package_swiftui_app.sh for the SwiftUI app." >&2
cargo build --release

APP_DIR="target/release/CognitiveMediator.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp target/release/knowledge-mapper "$APP_DIR/Contents/MacOS/knowledge-mapper"
cp assets/Info.plist "$APP_DIR/Contents/Info.plist"

mkdir -p "$APP_DIR/Contents/Resources/scripts"
cp scripts/mlx_runner.py "$APP_DIR/Contents/Resources/scripts/mlx_runner.py"
cp scripts/mlx_sidecar.py "$APP_DIR/Contents/Resources/scripts/mlx_sidecar.py"

# Copy app icon
if [ -f "assets/AppIcon.icns" ]; then
    cp assets/AppIcon.icns "$APP_DIR/Contents/Resources/AppIcon.icns"
    echo "Copied AppIcon.icns"
fi

echo "Packaged $APP_DIR"
