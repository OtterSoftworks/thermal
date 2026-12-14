#!/bin/bash
# Thermal: fan control for Apple Silicon Macs
# SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds a release installer: dist/Thermal-<version>.pkg with the menu bar app, the daemon and
# its LaunchDaemon plist, fanctl and thermal-uninstall. No sudo needed.
#
# Unsigned by default (ad-hoc signed binaries; Gatekeeper asks for confirmation on download).
# For a signed, notarizable build set:
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)"
#   INSTALLER_IDENTITY="Developer ID Installer: Name (TEAMID)"
# then notarize: xcrun notarytool submit dist/Thermal-*.pkg --wait … && xcrun stapler staple dist/Thermal-*.pkg
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(cat VERSION)
LABEL=nl.ottersoftware.thermal.daemon
SIGN_IDENTITY=${SIGN_IDENTITY:--}
INSTALLER_IDENTITY=${INSTALLER_IDENTITY:-}
OUT=dist/Thermal-$VERSION.pkg
# Assemble on the system disk: volumes that keep metadata in ._ files (exFAT, network shares)
# would leak those into the payload.
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ROOT=$WORK/root
export COPYFILE_DISABLE=1

sign() { # sign <file> <identifier>
    if [[ $SIGN_IDENTITY == - ]]; then
        codesign --force --sign - --options runtime --identifier "$2" "$1"
    else
        codesign --force --sign "$SIGN_IDENTITY" --identifier "$2" --options runtime --timestamp "$1"
    fi
}

echo "==> Building $VERSION"
swift build -c release --product thermald
swift build -c release --product fanctl
SIGN_IDENTITY=$SIGN_IDENTITY Scripts/bundle-app.sh

echo "==> Assembling"
rm -f "$OUT"
mkdir -p "$ROOT/Applications" "$ROOT/Library/PrivilegedHelperTools" "$ROOT/Library/LaunchDaemons" "$ROOT/usr/local/bin"
ditto dist/Thermal.app "$ROOT/Applications/Thermal.app"
cp .build/release/thermald "$ROOT/Library/PrivilegedHelperTools/$LABEL"
cp .build/release/fanctl "$ROOT/usr/local/bin/fanctl"
cp "Scripts/$LABEL.plist" "$ROOT/Library/LaunchDaemons/$LABEL.plist"
cp Scripts/uninstall.sh "$ROOT/usr/local/bin/thermal-uninstall"
chmod 755 "$ROOT/usr/local/bin/"* "$ROOT/Library/PrivilegedHelperTools/$LABEL"
chmod 644 "$ROOT/Library/LaunchDaemons/$LABEL.plist"
sign "$ROOT/Library/PrivilegedHelperTools/$LABEL" "$LABEL"
sign "$ROOT/usr/local/bin/fanctl" nl.ottersoftware.thermal.fanctl

echo "==> Packaging"
# Install exactly at /Applications (never "relocate" onto another copy of the app).
cp -X Scripts/pkg/preinstall Scripts/pkg/postinstall "$WORK/" && mkdir "$WORK/scripts" && mv "$WORK/preinstall" "$WORK/postinstall" "$WORK/scripts/"
# Extended attributes (e.g. com.apple.provenance) would become ._ files in the payload.
xattr -cr "$ROOT" "$WORK/scripts"
pkgbuild --analyze --root "$ROOT" "$WORK/components.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$WORK/components.plist"
mkdir "$WORK/components"
pkgbuild --root "$ROOT" --component-plist "$WORK/components.plist" --scripts "$WORK/scripts" \
    --identifier nl.ottersoftware.thermal.pkg --version "$VERSION" --install-location / \
    "$WORK/components/component.pkg"
# Product archive: lets Installer check the Mac (Apple Silicon, macOS 14+) before installing.
sed "s/@VERSION@/$VERSION/" Scripts/pkg/distribution.xml > "$WORK/distribution.xml"
ARGS=(--distribution "$WORK/distribution.xml" --package-path "$WORK/components")
if [[ -n $INSTALLER_IDENTITY ]]; then ARGS+=(--sign "$INSTALLER_IDENTITY" --timestamp); fi
productbuild "${ARGS[@]}" "$WORK/out.pkg"
cp -X "$WORK/out.pkg" "$OUT"
# Hash from inside dist/ so the .sha256 holds the bare file name: `shasum -c` works next to the download.
(cd "$(dirname "$OUT")" && shasum -a 256 "$(basename "$OUT")" | tee "$(basename "$OUT").sha256")
echo "Built $OUT"
