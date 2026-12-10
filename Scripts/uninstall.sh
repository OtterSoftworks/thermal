#!/bin/bash
# Stops thermald (it hands the fans back to macOS on exit) and removes it.
# --purge also removes the config in /Library/Application Support/Thermal.
set -euo pipefail
LABEL=local.thermal.daemon
sudo /bin/bash -euo pipefail -c "
    launchctl bootout system/$LABEL 2>/dev/null || true
    rm -f /Library/PrivilegedHelperTools/$LABEL /Library/LaunchDaemons/$LABEL.plist /usr/local/bin/fanctl
    if [[ '${1:-}' == --purge ]]; then rm -rf '/Library/Application Support/Thermal' /Library/Logs/Thermal; fi
"
echo "Thermal daemon removed; fans are back under macOS control."
