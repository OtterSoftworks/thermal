#!/bin/bash
# Thermal: fan control for Apple Silicon Macs
# SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
# SPDX-License-Identifier: GPL-3.0-or-later

# Stops thermald (it hands the fans back to macOS on exit) and removes it, fanctl and Thermal.app.
# Installed from the .pkg as `thermal-uninstall`. Run as yourself (it asks for your password).
# --purge also removes the config, history and logs in /Library and your app preferences.
set -euo pipefail
LABEL=nl.ottersoftware.thermal.daemon
APP=/Applications/Thermal.app
PURGE=false
[[ ${1:-} == --purge ]] && PURGE=true

# The person the app's login item and preferences belong to (also when run with sudo).
USER_NAME=${SUDO_USER:-$(id -un)}
as_user() { if [[ $EUID -eq 0 ]]; then sudo -u "$USER_NAME" "$@"; else "$@"; fi; }

pkill -x Thermal 2>/dev/null || true
if [[ -x $APP/Contents/MacOS/Thermal ]]; then as_user "$APP/Contents/MacOS/Thermal" --unregister-login-item || true; fi
if $PURGE; then as_user defaults delete nl.ottersoftware.thermal >/dev/null 2>&1 || true; fi

# Root part. Arguments are passed as data, never pasted into the script. The daemon hands the
# fans back when launchd stops it (and the next start of any version would release them too).
sudo /bin/bash -euo pipefail -c '
    label=$1 app=$2 purge=$3
    launchctl bootout "system/$label" 2>/dev/null || true
    rm -rf "$app"
    rm -f "/Library/PrivilegedHelperTools/$label" "/Library/LaunchDaemons/$label.plist" \
        /usr/local/bin/fanctl /usr/local/bin/thermal-uninstall
    pkgutil --forget nl.ottersoftware.thermal.pkg >/dev/null 2>&1 || true
    if [[ $purge == true ]]; then rm -rf "/Library/Application Support/Thermal" /Library/Logs/Thermal; fi
' _ "$LABEL" "$APP" "$PURGE"
echo "Thermal removed (daemon, fanctl, app, login item); fans are back under macOS control."
if $PURGE; then echo "Settings, history, logs and preferences removed."; fi
