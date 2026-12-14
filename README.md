<p align="center"><img src="Assets/AppIcon.png" width="128" alt="Thermal icon"></p>

# Thermal

A free, open-source fan controller for Apple Silicon Macs that knows what you're doing.

Apple's fan control waits for heat to build up. Thermal follows a curve you choose, and when it
sees a build, a VM, a video export or a local model start, it spins the fans up *before* the
chip gets hot, then lets them wind down slowly afterwards. Quiet when you're reading, ahead of
the heat when you're working.

> Status: 0.3, first public release. Built and tested on a 16" MacBook Pro with M4 Pro on
> macOS 27. Other Apple Silicon Macs should work; please report how it goes
> (`fanctl doctor` output helps).

<p align="center">
  <img src="docs/screenshots/menu.png" height="560" alt="The menu bar popover: fan speeds, CPU, GPU and hot spot temperatures with trend, profile switcher, Boost and modifiers">
  &nbsp;
  <img src="docs/screenshots/overview.png" height="560" alt="Thermal's Overview: both fans with their speed and target, the active profile and modifiers, CPU and GPU temperatures with trend, and a one-hour history of temperatures and fan speeds">
</p>

## Features

- **Profiles and curves:** Apple Auto, Silent, Balanced, Performance, Max, or your own. Per-fan
  or linked curves on any sensor or group (CPU, GPU, SoC, memory, SSD, battery), edited live.
- **Modifiers that stack:** *Build* raises the curve and sets a floor, *Call* caps the noise,
  *Boost* runs at maximum for a while, or make your own. Each shows exactly how it changes the
  active curve, alone and stacked.
- **Workload detection:** builds (Rust, Swift, C/C++, Go, Java, JS), containers and VMs, video and
  3D, local AI, or anything working hard switch modifiers on by themselves, with a cooldown so
  the fans don't flap between incremental builds.
- **Learn mode:** busy processes no rule knows are suggested as new workloads, one click to add.
- **Automation rules:** power source, battery level, Low Power Mode, thermal pressure, lid,
  calls, running or frontmost apps, external displays, time of day.
- **Menu bar app:** temperature and trend at a glance; overview with 24 h history; every sensor by
  category; one Control page for profiles, modifiers and rules; search across everything.
- **Scriptable:** `fanctl` for the terminal, `thermal://` links for Shortcuts and launchers,
  global hotkeys, optional notifications.
- **Light:** the daemon uses about 0.1–0.3 % CPU and 13 MB of memory; the app polls only while open.

## Screenshots

| Curve editor | Modifier and workload detection |
|---|---|
| <img src="docs/screenshots/curve-editor.png" alt="Control page with the Performance profile's curve: drag points, the live temperature marker, what happens below the first point and which sensors the curve follows"> | <img src="docs/screenshots/modifier.png" alt="The Build modifier: the workloads that switch it on (Rust, Swift, C/C++, Go/Java, JS/TS builds) and its effect on the active curve"> |
| Drag points; the orange marker is the live temperature. | Build switches on during builds and raises the curve. |

<details>
<summary>Sensors page</summary>

<img src="docs/screenshots/sensors.png" width="700" alt="Sensors page: CPU performance core clusters and per-core sensors with averages, minimums, maximums and idle sensors marked">

</details>

## Safety

Fans are hardware; Thermal is built to fail towards macOS:

- Fan speeds never go below each fan's minimum or above its maximum.
- **Emergency override:** when the hottest CPU or GPU sensor reaches 100 °C (configurable,
  80–105), all fans go to maximum until it drops to 90 °C. Nothing can turn this off.
- The daemon hands every fan back to macOS when it exits, crashes, sleeps, loses its sensors
  or can't unlock fan control, and again on every start.
- `fanctl doctor` checks that taking and returning control works; it runs by itself after each
  macOS update, and the app warns if it fails.
- Run only one fan tool at a time. Thermal warns if Macs Fan Control, TG Pro, smcFanControl or
  iStat Menus is running, or if something else keeps overwriting fan speeds.

## Install

Requirements: an Apple Silicon Mac with macOS 14 or later (CI tests macOS 15 and 26; developed on macOS 27). Macs without fans, such as the MacBook Air, only get temperature monitoring.

**Installer:** download `Thermal-<version>.pkg` from
[Releases](https://github.com/OtterSoftworks/thermal/releases) and open it. It installs the app,
the daemon and `fanctl`. If the release says *unsigned*, macOS blocks it at first: open System
Settings › Privacy & Security and click **Open Anyway**.

**From source** (needs Swift 6: Xcode or the Command Line Tools):

```sh
git clone https://github.com/OtterSoftworks/thermal.git
cd thermal
Scripts/install.sh          # builds, then asks for sudo to install the daemon
```

**Uninstall:** `thermal-uninstall` (installer) or `Scripts/uninstall.sh` (source); add
`--purge` to also remove settings and logs. Fans go back to macOS.

## Use

Click the temperature in the menu bar for fans, profiles, boost and modifiers; **Open Thermal…**
for the full window. Quitting the app doesn't stop fan control (the daemon does that), so your
curve keeps working without the app.

```sh
fanctl                      # fans, temperatures, profile, and why
fanctl watch                # live view
fanctl profile performance  # switch profile (apple, silent, balanced, performance, max, yours)
fanctl boost 15m            # max fans for 15 minutes (fanctl boost off)
fanctl mod build on         # stack the Build modifier; `off` starts its cooldown
fanctl set all 40%          # pin fans (fanctl set all clear)
fanctl workloads            # what workload detection sees now
fanctl learn                # suggested workloads (fanctl learn add zig)
fanctl rules                # automation rules and which conditions hold now
fanctl history 6h           # temperatures, fan use and events (24 h kept)
fanctl doctor               # check that fan control works on this Mac
fanctl bench --minutes 5    # Apple Auto vs your profile under the same load
fanctl --help               # everything else
```

Get ahead of the heat in scripts:

```sh
fanctl mod build on && cargo build --release; fanctl mod build off
open "thermal://boost?minutes=15"   # also: profile/<id>, profile/next, modifier/<id>/on, open/<page>
```

Links that change the fans are off until you allow them in Settings › Shortcuts and scripts.

Files: config `/Library/Application Support/Thermal/config.json`, log
`/Library/Logs/Thermal/thermald.log`.

## How it works

- `thermald` runs as root (LaunchDaemon `nl.ottersoftware.thermal.daemon`) and is the only part
  that writes to the SMC. It reads temperatures from the SMC and the HID sensor service, runs
  the curves, modifiers, rules and workload detection, and serves status over XPC. Changes
  require an admin account.
- `Thermal.app` is the menu bar app; `fanctl` is the command-line client.
- `ThermalCore` holds all control logic as pure, unit-tested Swift.

Every fanctl command: [docs/fanctl.md](docs/fanctl.md). Design notes, measurements and decisions: [docs/DESIGN.md](docs/DESIGN.md).

## FAQ

**Intel Macs?** No: Apple Silicon only (the SMC handover works differently on Intel).

**Will it damage my Mac?** It can't go outside the fan limits the SMC reports, the emergency
override always applies, and anything unexpected hands control back to macOS. Like any fan tool,
use it at your own risk (see the license).

**Why does my Mac get warmer with Silent?** Silent trades temperature for quiet; macOS still
throttles the chip if needed. `fanctl bench` shows the trade-off on your Mac.

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md). Please report vulnerabilities privately, as described in
[SECURITY.md](SECURITY.md).

## License

Copyright © 2026 Joris Neuteboom, OtterSoftware.

Thermal is free software: you can redistribute it and/or modify it under the terms of the
[GNU General Public License](LICENSE) as published by the Free Software Foundation, either
version 3 of the License, or (at your option) any later version (`GPL-3.0-or-later`). It is
distributed in the hope that it will be useful, but without any warranty; see the license for
details.

Thermal is not affiliated with Apple.
