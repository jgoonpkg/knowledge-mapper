#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="CognitiveMediator"
APP_DIR="${ROOT_DIR}/target/release/${APP_NAME}.app"
SWIFT_APP_DIR="${ROOT_DIR}/packages/CognitiveMediatorApp"

echo "==> Step 1: Building Rust core and MCP binary in release mode..."
cd "${ROOT_DIR}"
cargo build --lib --bin knowledge-mapper --release

echo "==> Step 2: Building SwiftUI application in release mode..."
cd "${SWIFT_APP_DIR}"
swift build -c release

SWIFT_BIN="${SWIFT_APP_DIR}/.build/release/CognitiveMediatorApp"

echo "==> Step 3: Assembling macOS .app bundle at ${APP_DIR}..."
rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS"
mkdir -p "${APP_DIR}/Contents/Frameworks"
mkdir -p "${APP_DIR}/Contents/Resources"

# 1. Copy Swift binary and standalone MCP/CLI binary
cp "${SWIFT_BIN}" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/target/release/knowledge-mapper" "${APP_DIR}/Contents/MacOS/knowledge-mapper"

# 2. Copy embedded Rust dynamic library
cp "${ROOT_DIR}/target/release/libknowledge_mapper.dylib" "${APP_DIR}/Contents/Frameworks/"

# 3. Configure rpath so the binary looks in Contents/Frameworks
install_name_tool -change "$(otool -L "${APP_DIR}/Contents/MacOS/${APP_NAME}" | grep libknowledge_mapper | awk '{print $1}')" "@rpath/libknowledge_mapper.dylib" "${APP_DIR}/Contents/MacOS/${APP_NAME}" 2>/dev/null || true
install_name_tool -id "@rpath/libknowledge_mapper.dylib" "${APP_DIR}/Contents/Frameworks/libknowledge_mapper.dylib" 2>/dev/null || true
install_name_tool -add_rpath "@executable_path/../Frameworks" "${APP_DIR}/Contents/MacOS/${APP_NAME}" 2>/dev/null || true

# 4. Copy Icon
if [[ -f "${ROOT_DIR}/assets/AppIcon.icns" ]]; then
    cp "${ROOT_DIR}/assets/AppIcon.icns" "${APP_DIR}/Contents/Resources/AppIcon.icns"
fi

# 5. Write Info.plist
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "${ROOT_DIR}/Cargo.toml" | head -1)"
cat << EOF > "${APP_DIR}/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>CognitiveMediator</string>
    <key>CFBundleIdentifier</key>
    <string>com.knowledgemapper.cognitivemediator</string>
    <key>CFBundleName</key>
    <string>Cognitive Mediator</string>
    <key>CFBundleDisplayName</key>
    <string>Cognitive Mediator</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION//./}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
</dict>
</plist>
EOF

echo "==> Step 4: Ad-hoc code signing bundle..."
codesign --force --deep --sign - "${APP_DIR}"

echo "==> Successfully packaged ${APP_DIR}!"
