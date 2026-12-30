#!/bin/bash
# Thermal: fan control for Apple Silicon Macs
# SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds the menu bar app and assembles dist/Thermal.app. Building needs no sudo; --install asks
# for it only to replace a copy you don't own (from the .pkg) or if you can't write /Applications.
# Usage: Scripts/bundle-app.sh [--install]   (--install copies it to /Applications and launches it)
# Signing: ad-hoc by default; set SIGN_IDENTITY="Developer ID Application: …" for a release
# signature (hardened runtime + timestamp, as notarization requires).
set -euo pipefail
cd "$(dirname "$0")/.."

ID=nl.ottersoftware.thermal
VERSION=$(cat VERSION)
SIGN_IDENTITY=${SIGN_IDENTITY:--}
APP=dist/Thermal.app

swift build -c release --product Thermal

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Thermal "$APP/Contents/MacOS/Thermal"
cp Assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns" # regenerate: swift Scripts/make-icon.swift .
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>$ID</string>
    <key>CFBundleName</key><string>Thermal</string>
    <key>CFBundleDisplayName</key><string>Thermal</string>
    <key>CFBundleExecutable</key><string>Thermal</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>NSHumanReadableCopyright</key><string>© 2026 Joris Neuteboom, OtterSoftware. GPL-3.0-or-later. Fan control for Apple Silicon Macs.</string>
    <key>CFBundleURLTypes</key>
    <array><dict>
        <key>CFBundleURLName</key><string>$ID</string>
        <key>CFBundleURLSchemes</key><array><string>thermal</string></array>
    </dict></array>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
if [[ $SIGN_IDENTITY == - ]]; then
    codesign --force --sign - --options runtime --identifier "$ID" "$APP"
else
    codesign --force --sign "$SIGN_IDENTITY" --identifier "$ID" --options runtime --timestamp "$APP"
fi
echo "Built $APP"

if [[ ${1:-} == --install ]]; then
    DEST=/Applications/Thermal.app
    run() { "$@"; }
    [[ -w /Applications ]] || run() { sudo "$@"; }
    # Remove the old copy before closing the running app: if that fails, it keeps running.
    if [[ -e $DEST && ! -O $DEST ]]; then
        echo "$DEST belongs to another user (installed by the .pkg?); removing it needs sudo"
        sudo rm -rf "$DEST"
    else
        run rm -rf "$DEST"
    fi
    pkill -x Thermal 2>/dev/null || true
    run ditto "$APP" "$DEST"
    open "$DEST"
    echo "Installed $DEST"
fi
