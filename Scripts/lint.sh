#!/bin/bash
# Lints everything, like `cargo fmt --check && cargo clippy`:
#   SwiftFormat (formatting, .swiftformat), SwiftLint (.swiftlint.yml),
#   ShellCheck for the scripts and actionlint for the GitHub workflows.
# Usage: Scripts/lint.sh [--fix]   (--fix formats the code and applies SwiftLint's autocorrections)
# Needs: brew install swiftformat swiftlint shellcheck actionlint
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

# SwiftLint loads SourceKit from the active toolchain; with only the Command Line Tools it
# needs to be told where that is.
if [[ -z ${TOOLCHAIN_DIR:-} && $(xcode-select -p) == *CommandLineTools* ]]; then
    export TOOLCHAIN_DIR=/Library/Developer/CommandLineTools
fi

FIX=false
[[ ${1:-} == --fix ]] && FIX=true
status=0
step() { echo "==> $1"; }

SHELL_FILES=(Scripts/*.sh Scripts/pkg/preinstall Scripts/pkg/postinstall)

if $FIX; then
    step "swiftformat (fix)"
    swiftformat . --quiet || status=1
    step "swiftlint (fix)"
    swiftlint lint --fix --quiet || status=1
fi

step "swiftformat"
swiftformat . --lint --quiet || status=1

step "swiftlint"
# Warnings (size and complexity hot spots) are shown; errors fail.
swiftlint lint --quiet || status=1

if command -v shellcheck >/dev/null; then
    step "shellcheck"
    shellcheck "${SHELL_FILES[@]}" || status=1
else
    echo "shellcheck not installed; skipped" >&2
fi

if command -v actionlint >/dev/null; then
    step "actionlint"
    actionlint || status=1
else
    echo "actionlint not installed; skipped" >&2
fi

if [[ $status -eq 0 ]]; then echo "==> lint passed"; else echo "==> lint failed" >&2; fi
exit $status
