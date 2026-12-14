#!/bin/bash
# Thermal: fan control for Apple Silicon Macs
# SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
# SPDX-License-Identifier: GPL-3.0-or-later

# Runs the unit tests. The Command Line Tools ship the Testing macro plugin but SwiftPM
# does not pass its path, so it is added here (not needed with full Xcode).
set -euo pipefail
cd "$(dirname "$0")/.."
PLUGIN=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
if [[ -d $PLUGIN ]]; then
    exec swift test -Xswiftc -plugin-path -Xswiftc "$PLUGIN" "$@"
else
    exec swift test "$@"
fi
