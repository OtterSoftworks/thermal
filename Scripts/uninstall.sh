#!/bin/bash
# Stops thermald (it hands the fans back to macOS on exit) and removes it, fanctl and Thermal.app.
# Installed from the .pkg as `thermal-uninstall`. --purge also removes the config in /Library/Application Support/Thermal.
set -euo pipefail
LABEL=nl.ottersoftware.thermal.daemon
pkill -x Thermal 2>/dev/null || true
rm -rf /Applications/Thermal.app
sudo /bin/bash -euo pipefail -c "
    launchctl bootout system/$LABEL 2>/dev/null || true
    # The daemon hands the fans back on SIGTERM; make sure, even if it was killed or not running.
    if [[ -x /usr/local/bin/fanctl ]]; then /usr/local/bin/fanctl diag auto >/dev/null 2>&1 || true; fi
    rm -f /Library/PrivilegedHelperTools/$LABEL /Library/LaunchDaemons/$LABEL.plist /usr/local/bin/fanctl /usr/local/bin/thermal-uninstall
    pkgutil --forget nl.ottersoftware.thermal.pkg >/dev/null 2>&1 || true
    if [[ '${1:-}' == --purge ]]; then rm -rf '/Library/Application Support/Thermal' /Library/Logs/Thermal; fi
"
echo "Thermal removed (daemon, fanctl, app); fans are back under macOS control."
