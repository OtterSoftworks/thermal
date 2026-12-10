# Thermal

A free, scriptable fan controller for Apple Silicon Macs (built and tested on an M4 Pro MacBook Pro).
Design: [docs/DESIGN.md](docs/DESIGN.md).

## Status
Phase 1: root daemon (`thermald`) and CLI (`fanctl`). The menu bar app comes in Phase 2.

## Build, test, install
```sh
swift build                 # debug build
Scripts/test.sh             # unit tests (works with Command Line Tools only)
Scripts/install.sh          # builds and installs the daemon + /usr/local/bin/fanctl (asks for sudo)
Scripts/uninstall.sh        # removes it; fans go back to macOS (--purge also removes the config)
```

Command Line Tools only (no Xcode)? Run `sudo Scripts/fix-clt-paths.sh` once to silence the
harmless `ld: warning: search path '…/CommandLineTools/Developer/…' not found` lines (SwiftPM
expects a folder layout that only Xcode has; the script links it to the real folders).

## Use
```sh
fanctl                      # status: fans, temperatures, profile, and why
fanctl watch                # live view
fanctl profiles             # apple, silent, balanced, performance, max + modifiers
fanctl profile performance
fanctl boost 15m            # max fans for 15 minutes (fanctl boost off)
fanctl set all 40%          # pin fans (fanctl set all clear)
fanctl mod build on         # stack the "build" modifier; `off` starts its cooldown
fanctl config get > my.json; fanctl config set my.json
fanctl diag …               # raw SMC diagnostics (stop the daemon first for write tests)
```

Wrap heavy work so the fans get ahead of the heat:
```sh
fanctl mod build on && cargo build --release; fanctl mod build off
```

Logs: `/Library/Logs/Thermal/thermald.log`. Config: `/Library/Application Support/Thermal/config.json`.
