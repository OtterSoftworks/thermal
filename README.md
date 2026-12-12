# Thermal

A free, scriptable fan controller for Apple Silicon Macs (built and tested on an M4 Pro MacBook Pro).
Design: [docs/DESIGN.md](docs/DESIGN.md).

## Status
Phases 0–4 done: root daemon (`thermald`), CLI (`fanctl`), menu bar app (`Thermal.app`) with a
Control page (profiles + curve editor, modifiers with their triggers and effect on the curve,
automation rules with a condition editor) and universal search. Workload detection switches
modifiers automatically; rules react to power, thermal pressure, lid, calls, apps, displays and
time of day (event-driven). Phase 6: 24 h history kept by the daemon (Overview ranges 10 min–24 h with events; `fanctl
history`), warnings when another fan tool runs or overwrites fan speeds, app icon and About,
any sensor or sensor group as a curve input, menu bar temperature choice (hottest/CPU/GPU).
Next: learn mode and pre-cooling from history.

Phase 5: thermal:// URLs for Shortcuts and launchers, global hotkeys (Boost ⌃⌥⌘B, next profile
⌃⌥⌘P by default), optional notifications, and more fanctl (profile new/delete, curve, --json).

## Build, test, install
```sh
swift build                 # debug build
Scripts/test.sh             # unit tests (works with Command Line Tools only)
Scripts/install.sh          # builds and installs the daemon, /usr/local/bin/fanctl and /Applications/Thermal.app (asks for sudo)
Scripts/bundle-app.sh --install   # app only (no sudo), when only Sources/ThermalApp changed
Scripts/uninstall.sh        # removes all of it; fans go back to macOS (--purge also removes the config)
```

Command Line Tools only (no Xcode)? Run `sudo Scripts/fix-clt-paths.sh` once to silence the
harmless `ld: warning: search path '…/CommandLineTools/Developer/…' not found` lines (SwiftPM
expects a folder layout that only Xcode has; the script links it to the real folders).

## Use
The menu bar shows the warmest part's average temperature with a trend arrow (↑ rising, → stable,
↓ falling). Click it for fans, temperatures, profiles, boost and modifiers; "Open Thermal…" opens
the window (overview with history, all sensors by category, profile/curve editor, modifiers,
settings). Quitting the app does not stop fan control: that is the daemon's job.

```sh
fanctl                      # status: fans, temperatures, profile, and why
fanctl watch                # live view
fanctl profiles             # apple, silent, balanced, performance, max + modifiers
fanctl profile performance
fanctl boost 15m            # max fans for 15 minutes (fanctl boost off)
fanctl set all 40%          # pin fans (fanctl set all clear)
fanctl mod build on         # stack the "build" modifier; `off` starts its cooldown
fanctl workloads            # workload detection and what it sees now (fanctl workload vm off)
fanctl rules                # automation rules, which conditions hold now (fanctl rule night on)
fanctl profile new "Quiet desk" --from silent   # then: fanctl curve quiet-desk set 55:0,70:20,85:60,95:100
fanctl curve balanced       # show a curve (as text you can paste back with `set`)
fanctl profiles --json      # --json on profiles, workloads, rules, curve, status
open "thermal://boost?minutes=15"   # also profile/<id>, profile/next, modifier/<id>/on, pins/clear, open/<page>
fanctl history 6h           # temperatures, fan use and events (24 h kept; --json)
fanctl config get > my.json; fanctl config set my.json
fanctl fanmap               # experiment: which sensors each fan cools (~5 min, loud)
fanctl diag …               # raw SMC diagnostics (stop the daemon first for write tests)
```

Wrap heavy work so the fans get ahead of the heat:
```sh
fanctl mod build on && cargo build --release; fanctl mod build off
```

Logs: `/Library/Logs/Thermal/thermald.log`. Config: `/Library/Application Support/Thermal/config.json`.
