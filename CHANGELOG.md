# Changelog

## Unreleased

- Fixed false "Another fan tool is active" warnings: Thermal could mistake its own previous fan
  target, still read back just after a change, for another program's.
- `Scripts/install.sh` can replace an app that was installed by the `.pkg` (owned by root).

## 0.3.0 (2026-12-14)

First public release.

- **Fan control for Apple Silicon** through a root daemon (`thermald`) that hands fans back to
  macOS whenever it isn't sure: on exit, crash, sleep, missing sensors or a failed unlock.
  Emergency override: all fans to maximum when the hottest CPU or GPU sensor reaches the limit.
- **Profiles and curves:** Apple Auto, Silent, Balanced, Performance, Max and your own; per-fan or
  linked curves on any sensor or sensor group, with a live curve editor.
- **Modifiers** that stack on the profile (Build, Heavy, Call, Boost and your own): raise the
  curve, add speed, set a minimum or a cap, with a cooldown so fans don't flap between builds.
- **Workload detection** switches modifiers on by itself for builds (Rust, Swift, C/C++, Go,
  Java, JS), containers and VMs, video and 3D, local AI, and anything working hard.
- **Learn mode** suggests busy processes no workload rule knows yet.
- **Automation rules** on power source, battery, Low Power Mode, thermal pressure, lid, calls,
  apps, displays and time of day.
- **Menu bar app** with an overview (24 h history and events), all sensors by category, the
  Control page (profiles, modifiers, rules) and universal search.
- **`fanctl`** for the terminal and scripts, `thermal://` links for Shortcuts, global hotkeys,
  notifications.
- **`fanctl doctor`**: a self-check that also runs by itself after each macOS update.
- **`fanctl bench`**: the same CPU load under Apple Auto and a Thermal profile, compared.
- Warns when another fan tool is running or overwriting fan speeds.
- Macs without fans (MacBook Air) get temperature monitoring only.
- The app, `fanctl` and the daemon check that they are the same version.
- °C or °F everywhere (the default follows the region); VoiceOver labels throughout.
- Settings that can't be read are kept as a timestamped backup, and the reset is reported.
- Every `fanctl` command is documented in [docs/fanctl.md](docs/fanctl.md).
