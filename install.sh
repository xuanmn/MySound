#!/bin/bash

# MySound 1-Line Installer Script for macOS
set -euo pipefail

echo "================================================="
echo "🔊  MySound One-Line Installer"
echo "================================================="

ARCH=$(uname -m)
if [ "$ARCH" != "arm64" ]; then
    echo "❌ Error: MySound requires an Apple Silicon Mac (M1/M2/M3/M4/M5/M6 or newer)."
    echo "   Detected architecture: ${ARCH}"
    exit 1
fi

APP_NAME="MySound"
INSTALL_DIR="/Applications"
APP_PATH="${INSTALL_DIR}/${APP_NAME}.app"
STAGING_APP="${INSTALL_DIR}/.${APP_NAME}.app.staging.$$"
BACKUP_APP="${INSTALL_DIR}/.${APP_NAME}.app.backup.$$"
REPO="xuanmn/MySound"

if [ ! -w "$INSTALL_DIR" ]; then
    echo "❌ Error: Cannot write to ${INSTALL_DIR}."
    echo "   Re-run with administrator privileges or install manually via GitHub Releases."
    exit 1
fi

TMP_DIR=$(mktemp -d)
MOUNT_DIR=""
cleanup() {
    if [ -n "$MOUNT_DIR" ]; then
        hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || true
        rm -rf "$MOUNT_DIR"
    fi
    rm -rf "$STAGING_APP" "$TMP_DIR"
}
trap cleanup EXIT

echo "⬇️  Downloading latest MySound build..."
DMG_PATH="${TMP_DIR}/MySound.dmg"
DOWNLOAD_URL="https://github.com/${REPO}/releases/latest/download/${APP_NAME}.dmg"

curl -fSL --proto '=https' --tlsv1.2 "$DOWNLOAD_URL" -o "$DMG_PATH" || {
    echo "❌ Download failed. Please download MySound manually from GitHub Releases."
    exit 1
}

echo "📦 Mounting installer package..."
MOUNT_DIR=$(mktemp -d)
hdiutil attach "$DMG_PATH" -mountpoint "$MOUNT_DIR" -nobrowse -quiet

SOURCE_APP="${MOUNT_DIR}/${APP_NAME}.app"
if [ ! -d "$SOURCE_APP" ]; then
    echo "❌ Error: ${APP_NAME}.app not found inside downloaded DMG."
    exit 1
fi

echo "🚚 Staging and installing to ${INSTALL_DIR}..."
rm -rf "$STAGING_APP" "$BACKUP_APP"
ditto "$SOURCE_APP" "$STAGING_APP"

if ! codesign --verify --deep --strict "$STAGING_APP" 2>/dev/null; then
    echo "❌ Error: Downloaded ${APP_NAME}.app failed code signature verification."
    exit 1
fi
STAGING_AUDIO_ENT=$(codesign -d --entitlements - --xml "$STAGING_APP" 2>/dev/null | plutil -extract 'com\.apple\.security\.system-audio-capture' raw - 2>/dev/null || true)
if [ "$STAGING_AUDIO_ENT" != "true" ]; then
    echo "❌ Error: Downloaded ${APP_NAME}.app is missing required system-audio-capture entitlement (<true/>)."
    exit 1
fi

hdiutil detach "$MOUNT_DIR" -quiet
rmdir "$MOUNT_DIR" 2>/dev/null || true
MOUNT_DIR=""

# Request graceful quit first so applicationWillTerminate cleans up CoreAudio taps/aggregates,
# then fall back to SIGTERM if still running.
if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
    osascript -e "tell application \"${APP_NAME}\" to quit" 2>/dev/null || true
    for _ in $(seq 1 10); do
        pgrep -x "${APP_NAME}" >/dev/null 2>&1 || break
        sleep 0.2
    done
    if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
        killall "${APP_NAME}" 2>/dev/null || true
        for _ in $(seq 1 25); do
            pgrep -x "${APP_NAME}" >/dev/null 2>&1 || break
            sleep 0.2
        done
    fi
fi

# Atomic swap with rollback so an interrupted install never destroys an existing app
if [ -d "$APP_PATH" ]; then
    mv "$APP_PATH" "$BACKUP_APP"
fi

if mv "$STAGING_APP" "$APP_PATH"; then
    rm -rf "$BACKUP_APP"
else
    echo "❌ Error: Failed to move new app into ${APP_PATH}; restoring previous installation."
    rm -rf "$APP_PATH"
    if [ -d "$BACKUP_APP" ]; then
        mv "$BACKUP_APP" "$APP_PATH"
    fi
    exit 1
fi

echo "🛡️  Clearing Gatekeeper quarantine & checking signature..."
xattr -rd com.apple.quarantine "$APP_PATH" 2>/dev/null || true

# Only refresh signature for ad-hoc signed builds — never overwrite Developer ID signatures,
# and never re-sign without valid XML entitlements containing system-audio-capture.
CS_INFO=$(codesign -dv "$APP_PATH" 2>&1 || true)
if grep -q "Signature=adhoc" <<< "$CS_INFO"; then
    ENTITLEMENTS_TMP="${TMP_DIR}/entitlements.plist"
    codesign -d --entitlements - --xml "$APP_PATH" > "$ENTITLEMENTS_TMP" 2>/dev/null || true
    if [ -s "$ENTITLEMENTS_TMP" ] && [ "$(plutil -extract 'com\.apple\.security\.system-audio-capture' raw "$ENTITLEMENTS_TMP" 2>/dev/null || true)" = "true" ]; then
        codesign --force --deep --sign - --entitlements "$ENTITLEMENTS_TMP" "$APP_PATH" 2>/dev/null || true
    fi
fi

echo "================================================="
echo "✅  MySound installed successfully to /Applications!"
echo "🚀  Launching MySound..."
echo "================================================="

open "$APP_PATH"
