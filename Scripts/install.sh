#!/bin/bash
# Thermal: fan control for Apple Silicon Macs
# SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds thermald + fanctl + Thermal.app; installs the daemon as a LaunchDaemon (asks for sudo),
# fanctl to /usr/local/bin and the menu bar app to /Applications (then launches it).
# Run as your normal user: the build must not run as root. App-only updates: Scripts/bundle-app.sh --install
set -euo pipefail
cd "$(dirname "$0")/.."

LABEL=nl.ottersoftware.thermal.daemon
BIN=/Library/PrivilegedHelperTools/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist
LOGDIR=/Library/Logs/Thermal
CLI=/usr/local/bin/fanctl

if [[ $EUID -eq 0 ]]; then
    echo "Run without sudo; the script asks for it when installing." >&2
    exit 1
fi
if [[ $(sysctl -n hw.optional.arm64 2>/dev/null) != 1 ]]; then
    echo "Thermal needs a Mac with Apple Silicon." >&2
    exit 1
fi
if (( $(sw_vers -productVersion | cut -d. -f1) < 14 )); then
    echo "Thermal needs macOS 14 or later." >&2
    exit 1
fi

echo "==> Building (release)"
swift build -c release --product thermald
swift build -c release --product fanctl
codesign --force --sign - --options runtime --identifier "$LABEL" .build/release/thermald
codesign --force --sign - --options runtime --identifier nl.ottersoftware.thermal.fanctl .build/release/fanctl

echo "==> Installing (sudo)"
sudo /bin/bash -euo pipefail -c "
    launchctl bootout system/$LABEL 2>/dev/null || true
    install -d -m 755 /Library/PrivilegedHelperTools '$LOGDIR' /usr/local/bin
    install -m 755 -o root -g wheel .build/release/thermald '$BIN'
    install -m 644 -o root -g wheel Scripts/$LABEL.plist '$PLIST'
    install -m 755 .build/release/fanctl '$CLI'
    launchctl bootstrap system '$PLIST'
"

echo "==> Installing the menu bar app"
Scripts/bundle-app.sh --install

sleep 2
echo "==> Installed. Daemon log: $LOGDIR/thermald.log"
"$CLI" status || true
