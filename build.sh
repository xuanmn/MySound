#!/bin/bash
set -euo pipefail

APP_NAME="MySound"
BUNDLE_ID="com.xuanmn.mysound"
BUILD_DIR="build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
MACOS_DIR="${APP_BUNDLE}/Contents/MacOS"
RESOURCES_DIR="${APP_BUNDLE}/Contents/Resources"

# Clean previous build
rm -rf "$BUILD_DIR"
mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"

if [ -f "Resources/AppIcon.icns" ]; then
    echo "Copying app icon..."
    cp "Resources/AppIcon.icns" "${RESOURCES_DIR}/"
fi

SDK_PATH=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
SDK_FLAGS=()
if [ -n "$SDK_PATH" ]; then
    SDK_FLAGS=(-sdk "$SDK_PATH")
fi

if [ -f "Tools/test_runner.swift" ]; then
    echo "Running unit tests..."
    # -Onone keeps assert() active; -O would strip every assertion and the tests could never fail.
    swiftc -Onone -swift-version 6 -strict-concurrency=complete "${SDK_FLAGS[@]}" \
        -import-objc-header Sources/RTAtomics.h \
        -o "${BUILD_DIR}/test_runner" \
        Sources/AppLogger.swift \
        Sources/AudioDSP.swift \
        Sources/VolumeStore.swift \
        Sources/AudioOutputDevice.swift \
        Sources/AudioTapManager.swift \
        Sources/VolumeControlView.swift \
        Sources/UpdateManager.swift \
        Tools/test_runner.swift \
        -target arm64-apple-macos14.2
    "${BUILD_DIR}/test_runner"
fi

echo "Compiling Swift files (Apple Silicon arm64 with WMO, Swift 6 strict concurrency & M1 CPU tuning)..."
swiftc -O -whole-module-optimization -swift-version 6 -strict-concurrency=complete -target-cpu apple-m1 "${SDK_FLAGS[@]}" \
    -import-objc-header Sources/RTAtomics.h \
    -o "${MACOS_DIR}/${APP_NAME}" \
    Sources/App.swift \
    Sources/AppLogger.swift \
    Sources/AudioDSP.swift \
    Sources/VolumeStore.swift \
    Sources/AudioOutputDevice.swift \
    Sources/VolumeControlView.swift \
    Sources/AudioTapManager.swift \
    Sources/UpdateManager.swift \
    -target arm64-apple-macos14.2



echo "Creating Info.plist..."

# Read version dynamically from version.json using native macOS plutil (handles compact & multi-line JSON)
if [ ! -f "version.json" ]; then
    echo "❌ Error: version.json not found." >&2
    exit 1
fi
APP_VERSION=$(plutil -extract version raw version.json 2>/dev/null || true)
if [ -z "$APP_VERSION" ]; then
    echo "❌ Error: Could not extract valid 'version' from version.json." >&2
    exit 1
fi
echo "Building version: ${APP_VERSION}"

cat <<EOF > "${APP_BUNDLE}/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>14.2</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>MySound needs access to audio to mix your application volumes.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>MySound needs access to system audio to capture per-app sounds.</string>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>MySound accesses audio output devices including Bluetooth headphones and speakers.</string>
    <key>NSBluetoothPeripheralUsageDescription</key>
    <string>MySound accesses audio output devices including Bluetooth headphones and speakers.</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
</dict>
</plist>
EOF

echo "Signing app..."
SIGNING_IDENTITY="${DEVELOPER_ID:--}"
if [ "$SIGNING_IDENTITY" != "-" ]; then
    echo "Signing with Developer ID Application identity: ${SIGNING_IDENTITY}"
    codesign --force --deep --timestamp --options runtime --sign "${SIGNING_IDENTITY}" --entitlements Entitlements.plist "${APP_BUNDLE}"
else
    echo "Signing with local ad-hoc identity..."
    codesign --force --deep --sign - --entitlements Entitlements.plist "${APP_BUNDLE}"
fi

echo "Build complete. App bundle created at ${APP_BUNDLE}"

if [ -n "${NOTARIZE_PROFILE:-}" ]; then
    echo "Notarizing app bundle before packaging ZIP & DMG using profile: ${NOTARIZE_PROFILE}..."
    NOTARIZE_ZIP="${BUILD_DIR}/${APP_NAME}-notarize.zip"
    ditto -c -k --keepParent "${APP_BUNDLE}" "${NOTARIZE_ZIP}"
    xcrun notarytool submit "${NOTARIZE_ZIP}" --keychain-profile "${NOTARIZE_PROFILE}" --wait
    rm -f "${NOTARIZE_ZIP}"
    echo "Stapling notarization ticket to ${APP_BUNDLE}..."
    xcrun stapler staple "${APP_BUNDLE}"
fi

echo "Packaging app for distribution..."
# Create a ZIP archive using ditto to match UpdateManager's `ditto -x -k` extraction
ditto -c -k --keepParent "${APP_BUNDLE}" "${BUILD_DIR}/${APP_NAME}.zip"

# Create a DMG installer file with Applications drag-and-drop link
echo "Creating DMG installer..."
DMG_STAGE="${BUILD_DIR}/dmg_stage"
rm -rf "$DMG_STAGE" "${BUILD_DIR}/${APP_NAME}.dmg"
mkdir -p "$DMG_STAGE"
cp -R "${APP_BUNDLE}" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"
if (diskutil image create from --help 2>&1 || true) | grep -q -- '--volumeName'; then
    diskutil image create from --format UDZO --volumeName "${APP_NAME}" "$DMG_STAGE" "${BUILD_DIR}/${APP_NAME}.dmg" > /dev/null
else
    hdiutil create -volname "${APP_NAME}" -srcfolder "$DMG_STAGE" -ov -format UDZO "${BUILD_DIR}/${APP_NAME}.dmg" > /dev/null
fi
rm -rf "$DMG_STAGE"

if [ "$SIGNING_IDENTITY" != "-" ]; then
    echo "Signing DMG installer..."
    codesign --force --sign "${SIGNING_IDENTITY}" "${BUILD_DIR}/${APP_NAME}.dmg"
fi

if [ -n "${NOTARIZE_PROFILE:-}" ]; then
    echo "Submitting DMG for Apple Notarization using profile: ${NOTARIZE_PROFILE}..."
    xcrun notarytool submit "${BUILD_DIR}/${APP_NAME}.dmg" --keychain-profile "${NOTARIZE_PROFILE}" --wait
    echo "Stapling notarization ticket to DMG..."
    xcrun stapler staple "${BUILD_DIR}/${APP_NAME}.dmg"
    echo "✅ Notarization and stapling complete!"
fi

echo "============================================================"
echo "✅  DMG Installer created at: ${BUILD_DIR}/${APP_NAME}.dmg"
echo "✅  ZIP Archive created at:   ${BUILD_DIR}/${APP_NAME}.zip"
echo ""
echo "   Users can double-click the .dmg file and drag ${APP_NAME}"
echo "   directly into their Applications folder!"
echo "============================================================"
echo "You can run it locally with: open ${APP_BUNDLE}"
