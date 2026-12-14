#!/bin/bash
# Thermal: fan control for Apple Silicon Macs
# SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
# SPDX-License-Identifier: GPL-3.0-or-later

# Silences SwiftPM's "ld: warning: search path '…/CommandLineTools/Developer/…' not found"
# on Macs with only the Command Line Tools (no Xcode).
#
# SwiftPM cannot ask xcrun for the macOS platform path without Xcode, so it falls back to
# <CLT>/Developer/{Library/Frameworks,usr/lib}, which do not exist. The real folders (with
# Testing.framework and friends) are <CLT>/Library/Developer/{Frameworks,usr/lib}.
# This creates the expected paths as symlinks to the real ones. Safe to re-run; a Command
# Line Tools update may remove them (just run it again). Undo: sudo rm -rf "<CLT>/Developer".
set -euo pipefail

CLT=$(xcode-select -p)
if [[ $CLT != *CommandLineTools* ]]; then
    echo "Active developer dir is $CLT (Xcode); nothing to fix."
    exit 0
fi
[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }

link() { # link <path SwiftPM expects> <real folder>
    local want=$1 real=$2
    [[ -d $real ]] || { echo "missing $real; skipping $want"; return; }
    if [[ -L $want || -e $want ]]; then
        echo "exists: $want"
    else
        mkdir -p "$(dirname "$want")"
        ln -s "$real" "$want"
        echo "linked: $want -> $real"
    fi
}

link "$CLT/Developer/Library/Frameworks" "$CLT/Library/Developer/Frameworks"
link "$CLT/Developer/usr/lib" "$CLT/Library/Developer/usr/lib"
