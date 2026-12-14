# Thermal: design notes

These notes were written while building Thermal: goals, measurements on real hardware, and the
decisions behind the code. Where they and the code disagree, the code wins.

Name: **Thermal**. Daemon `thermald` (launchd label and XPC service `nl.ottersoftware.thermal.daemon`), CLI `fanctl`.

## 1. Goals

- A free, open-source fan controller with every feature included: unlimited profiles, sensor-based curves, and automation.
- Smarter control: smoothing, hysteresis and ramp limits, so fans don't "hunt" up and down.
- Safe by default: it never runs fans below Apple's own automatic speed unless you allow that, and on any failure it hands control back to macOS.
- Native and light: Swift and SwiftUI, a menu bar app first, under 1% CPU.
- Scriptable: a CLI, `thermal://` links for Shortcuts and launchers, and global hotkeys.

Non-goals for v1: Intel Macs, Windows/Boot Camp, GPU vendor tools, cloud sync.

## 2. Target hardware

- **Apple Silicon only** (decided). Reference machine: 16" MacBook Pro M4 Pro (Mac16,7 / MacBookPro21,4).
  - 2 fans, "Left side" and "Right side", 1350–5777 RPM.
  - Sensors (as Macs Fan Control shows them): 4 efficiency cores, 10 performance cores, 5 GPU clusters, power manager die, power supply, Airport, battery (two of them), Thunderbolt L/R, trackpad (two of them), SSD.
- Intel is out of scope. The type decoder may still handle `fpe2`, but nothing is tested there.

### SMC facts (Apple Silicon) to verify in Phase 0
| Key | Meaning | Type |
|---|---|---|
| `FNum` | number of fans | ui8 |
| `F{n}Ac` | actual RPM | flt |
| `F{n}Mn` / `F{n}Mx` | min / max RPM | flt |
| `F{n}Tg` | target RPM (write) | flt |
| `F{n}Md` | mode 0 = auto, 1 = manual (write) | ui8 |
| `Ftst` | "force/test" unlock, needed on M-series before manual mode sticks | ui8 |

**Phase 0 findings (M4 Pro, macOS 27.2.1, read-only so far):**
- `FNum` = 2. Both fans read Mn 1350 and Mx 5777. `F{n}Ac` = 0 at idle, because the fans stop completely.
- `F{n}Md` reads **3** under system control (see the mode table below).
- `Ftst` exists (ui8, 0). `F{n}Tg`/`F{n}Md` have attribute 0xd4/0xd0, which means writable.
- The SMC has 3464 keys and roughly 100 `T*` temperature keys (flt), e.g. `TPD*`/`TRD*` near the CPU and `TB*T` for the battery.
- HID sensors: `PMU tdie1…14` (die), `gas gauge battery`, `NAND CH0 temp`. `PMU tdev*` returns garbage (−9200 °C) and must be filtered out.
- **Write sequence: verified 2026-12-10** (`fanctl diag test 0 3000 10`):
  - In mode 3, a direct `F0Md=1` is rejected with 0x82. `Ftst=1` is required.
  - After `Ftst=1`, `F0Md=1` was accepted on retry 50, **8.2 s after unlock**: the 3 s wait plus about 5 s of 100 ms retries.
  - It held 3000 RPM within ±60 RPM (actual 2953–3069) for 10 s, and thermalmonitord did not override it once.
  - Restore (`Md=0`, `Tg=0`, `Ftst=0`): the mode reads 0 at +1 s (fan spinning down, 1923 RPM). At +3 s thermalmonitord has reclaimed it (mode 3) and the fan has stopped.
  - **Design consequences:**
    - Unlocking takes about 8 s, so the daemon keeps `Ftst=1` for as long as *any* fan is managed, instead of toggling it per change.
    - A boost has up to 8 s of latency only when coming from Apple Auto.
    - "Apple Auto" profiles fully release the fans (`Ftst=0`).
    - Fans can stop entirely under system control at idle (Ac = 0).

- **Handoff experiment, verified 2026-12-10** (`fanctl diag handoff`):
  - **Second fan:** with `Ftst=1` already set, the second fan's `Md=1` is accepted in **0.1 s**. Only the first unlock is slow (7.9–9.9 s measured).
  - **While `Ftst=1`, macOS manages no fan.** The moment the unlock took effect, fan 1 (never touched) left mode 3 by itself: mode 0, target ~1458 RPM, just above its minimum. The daemon therefore holds *every* fan while any fan needs control. Fans meant for "Apple Auto" follow the fallback curve.
  - **`Tg=0` in manual mode stops the fan, then locks it.** Further `Md`/`Tg` writes return 0x82: it would not spin up again, leave manual mode, or be re-taken within 30 s. Only clearing `Ftst` frees it (it went back to mode 3 on restore). **The daemon never writes a target below `Mn`** while holding a fan, and there is no "off while controlled" mode. "Fans off at idle" means releasing all fans to macOS.
  - **Full restore** (`Md=0`, `Tg=0`, `Ftst=0`) works even from that locked state. Clearing `Ftst` is the master reset, so restore code must always reach it even when earlier writes fail.

**What the values mean.** None of this is Apple documentation. It is community reverse engineering, mainly from [agoodkind/macos-smc-fan research](https://github.com/agoodkind/macos-smc-fan/blob/main/docs/research.md), [exelban/stats `smc.swift`](https://github.com/exelban/stats/blob/master/SMC/smc.swift) and [stats#2928](https://github.com/exelban/stats/issues/2928). MFC's own docs only describe its UI: "sensor-based" means a linear ramp from a start temperature (min RPM) to a max temperature (max RPM).

| `F{n}Md` | Meaning |
|---|---|
| 0 | Auto: the system manages the fan. This is the value we **write** to hand control back. |
| 1 | Manual: the fan follows `F{n}Tg`. |
| 2 | Legacy T2 forced mode, not seen on Apple Silicon. |
| 3 | System/thermalmonitord in control. This is a **state the firmware reports**, never written. While in 3, writing 1 is rejected with SMC 0x82 unless `Ftst` = 1. |

- **Take control (M3/M4):**
  1. Try a direct write `Md=1`.
  2. If that fails, write `Ftst=1` and wait about 3 s.
  3. Retry `Md=1` every 100 ms, for up to 30 s (typically 3–6 s).
  4. Write `F{n}Tg` as a little-endian `flt`.
  M1 and M5 accept the direct write. M5 uses lowercase `F{n}md` and has no `Ftst`.
- **Give back:** `Md=0` and `Tg=0` per fan. Write `Ftst=0` only once *all* fans are back to auto. thermalmonitord then reclaims control on its own, so the mode returns to 3.
- **Holding control:** thermalmonitord reclaims the fans within seconds of the controlling process exiting, so a persistent root daemon must hold them. Control (and possibly `Ftst`) is lost on sleep, so the daemon re-runs the unlock after wake.
- **Limits:** `Mn`/`Mx` are recommendations. Targets of 0 RPM, and targets above Mx, reportedly work (tested on M4 Max). We clamp to [Mn, Mx] by default and allow 0 RPM ("fans off") as an opt-in. `Tg` writes sometimes return 0x87 but still apply, so verify by reading back.
- **MFC's helper** (`com.crystalidea.macsfancontrol.smcwrite`) is only a generic root "write key" proxy over XPC. All of its logic lived in the app.

**Sensor names for M4 / M4 Pro** (from [stats `values.swift`](https://github.com/exelban/stats/blob/master/Modules/Sensors/values.swift); verify against live readings):
| Group | SMC keys |
|---|---|
| CPU efficiency cores 1–4 | `Te05 Te0S Te09 Te0H` |
| CPU performance cores 1–8 | `Tp01 Tp05 Tp09 Tp0D Tp0V Tp0Y Tp0b Tp0e`. The M4 Pro has 10 P-cores, so two keys are still to be found. |
| GPU (M4 Pro/Max) | `Tg1U Tg1k`, plus `Tg0K Tg0L Tg0d Tg0e Tg0j Tg0k` |
| Memory proximity | `Tm0p Tm1p Tm2p` |
| Battery | `TB0T TB1T TB2T` |
| HID names | `pACC/eACC/GPU MTR Temp Sensor%`, `PMU tdie%` (die), `PMGR SOC Die`, `gas gauge battery`, `NAND CH% temp`. `PMU tdev%` returns garbage here. |

MFC's "CPU Core Average" / "GPU Cluster Average" are the mean of each group. We will offer mean, max and weighted.

**Sensor behaviour (measured):**
- **Groups by key family.**
  - `Tp*` (CPU P-cluster): about 50 valid keys. Idle cores read exactly 40.0.
  - `Te*` (E-cluster), `Tg*` (GPU), `Ts*` (SoC).
  - HID `PMU tdie1–14` (die).
- **Power-gated GPU keys read −4…4 °C.** Silicon sensors below 10 °C and keys reading exactly 0.0 are dropped (`SensorCatalog.isValid`).
- **25 s full CPU load:** the P-cluster max went 48 → 60 → 69 °C. Die sensors lag (38 → 46 °C).
- **Default curve and safety source:** the "hotspot", max(cpu, gpu).
- **Emergency:** at ≥ 100 °C all fans go to max, released below 90 °C.

- Temperatures: a mix of SMC keys (`Tp0x`, `Te0x`, `Tg0x`… which differ per chip) and the IOHIDEventSystem thermal sensors (PMU tdie/tdev). We read both and label them with a per-chip name map.
- Writes need **root**. Reads work as a normal user.
- Risk: a newer macOS or chip may change the unlock sequence (`Ftst`) or `thermalmonitord` may override our values. Phase 0 exists to find out.

## 3. Architecture

```
┌──────────────────────┐   XPC (Mach service)  ┌───────────────────────────┐
│ Thermal.app (user)   │ ◄───────────────────► │ thermald (root LaunchDaemon) │
│  AppKit status item  │  state stream, cmds    │  SMC read/write            │
│  + SwiftUI window    │                        │  Control loop (1–3 s)      │
└──────────────────────┘                        │  Profile + rule engine     │
┌──────────────────────┐                        │  Safety / watchdog         │
│ fanctl (CLI)         │ ◄────── XPC ─────────► │  Config store (JSON)       │
└──────────────────────┘                        └───────────────────────────┘
          shared: SMCKit (IOKit AppleSMC + HID temps), ThermalCore (model, control logic)
```

**Why the control loop runs in the daemon:** fans keep following the curve when the UI is closed, after logout, and at the login window. The UI only shows state and edits the config.

### Modules (one SwiftPM package)
- `CSMC`: C shim for the AppleSMC user client, HID temperature events, the process sampler, the crash guard and the `fanctl bench` load.
- `SMCKit`: opens `AppleSMC`, reads and writes keys, decodes types (flt, fpe2, sp78, ui8/16/32, flag), enumerates keys; sensor and process readers.
- `ThermalCore`: the domain model (sensors, curves, profiles, modifiers, rules, workloads) and all control logic (controller, modifier stacking, rule engine, workload detection and learn mode, history, self-check, config validation), pure and unit-tested without hardware.
- `thermald`: the daemon, which runs the loop, applies safety rules, serves XPC and persists config to `/Library/Application Support/Thermal/config.json`.
- `ThermalApp`: the menu bar app (`Thermal.app`).
- `fanctl`: the CLI.

## 4. Control model (the "smarter" part)

Each fan has one **mode**:
1. **Auto**: macOS controls it.
2. **Fixed**: a set RPM or %.
3. **Curve**: a temperature source maps to RPM through a curve.

**Temperature source** can be one sensor or a *composite*: max, average or weighted across a group (e.g. "max of CPU P-cores", "max(CPU, GPU)"). This is the biggest usability gain over MFC.

**Curve pipeline per tick (1 Hz, faster when it is ramping):**
1. Read the sensors and apply an EMA smoothing filter (configurable, default τ = 5 s).
2. Hysteresis: a falling temperature must drop ΔT (default 3 °C) below the point where it last rose before the fan slows down.
3. Map through a piecewise-linear curve (2–8 draggable points) to the target RPM.
4. ~~Floor policy: never below Apple's automatic speed.~~ This is **not possible**: once a fan is in manual mode, Apple's would-be speed is unknowable. Instead:
   - Each curve has an **idle behaviour** below its first point: `system` hands the fan back to macOS (fans off at idle, like Apple), or `minimum` holds it at the minimum RPM.
   - The built-in curves start *earlier* than Apple does. Measured on the M4 Pro, Apple kept the fans at 0 RPM up to ~69 °C under 25 s of full load.
   - Modifiers stack on top (§5).
5. Ramp limit: at most +X RPM/s going up (fast) and −Y RPM/s going down (slow), for a quiet spin-down.
6. Clamp to `[F_Mn, F_Mx]`, and write only if the change is more than 50 RPM, to avoid SMC churn.

## 4a. Temperatures: what the fans follow and what people see (decided 2026-12-10)

Findings on the M4 Pro: a single P-core bursts 20–30 °C above its cluster for a few seconds;
idle clusters power-gate, and their keys then vanish or read a 40.0 placeholder; gated GPU keys
read −4…4 °C.

- **Curves follow `Aggregate.typical`** (default source, config v2 migrates old configs): per
  category (P-cores, E-cores, GPU) `max(average, hot spot − 12 °C)`, then the warmest category.
  Single-core bursts no longer spin the fans up; a core pinned near its limit still counts;
  under sustained all-core load average ≈ max, so cooling is unchanged. P and E stay separate
  here so cool E-cores can't dilute a hot P-cluster.
- **Safety follows the hottest single sensor**, always.
- **Display** (`DisplayTemperatures`, never used for control): per-category smoothed averages
  and hot spots; "CPU" is P+E combined; the menu bar shows the warmest of CPU/GPU with a trend
  arrow (30 s slope, 3 °C/min to enter, 1.5 to leave). Gated groups keep their value and ease
  toward the coolest active one; the named source changes only at a 2 °C margin.
- **Sensor list** (`SensorHold`): sleeping sensors show their recent average marked idle,
  settling toward their active neighbours, and are excluded from category statistics. Any
  average restarts from the fresh reading when a sensor or group wakes (no stale 74 °C).
- **Fan map** (`fanctl fanmap`, measured): the left fan cools the CPU ~1 °C more (up to 2.9 °C
  per P-cluster); everything else is shared. Linked fans are the right default; for a quieter
  side, slow the right fan.

## 5. Profiles, automation and workload detection

What Macs Fan Control lacks or paywalls: presets, multi-point curves, composite sensors, and any automatic switching. All of these are core features here.

### 5.1 Profiles
- **Profile** = a per-fan mode/curve configuration plus a name, icon, optional hotkey, and optional **caps** (a max-RPM ceiling, e.g. for calls).
- Unlimited profiles, duplicated in one click, imported/exported as JSON.
- Built-in presets:
  - *Apple Auto*: hands control back to the system.
  - *Silent*: Auto, but capped near the minimum until 80 °C.
  - *Balanced*: a curve on the CPU+GPU max sensor, with the floor set to auto.
  - *Build*: early and steep, which keeps the chip out of its throttle zone.
  - *Performance*.
  - *Max*.

### 5.2 Triggers
Each rule is *trigger(s) → profile*, with a priority. Triggers can be combined with AND/OR.

| Trigger | Detail |
|---|---|
| **Workload / process** | A process name or path matches **and** (optionally) its CPU% stays above N for T s. Covers the whole process tree, so `cargo` → `rustc` ×12 counts as one workload. |
| CPU / GPU load | Total CPU% or GPU% above N for T s, regardless of which app is causing it. |
| App frontmost / running | E.g. Blender, Final Cut, a game in fullscreen. |
| Power | On AC, on battery, battery below N%, Low Power Mode on. |
| Time window | E.g. 22:00–08:00. |
| Call / meeting | Camera or microphone in use leads to a quiet profile with a cap. |
| Clamshell / external display | Lid closed at a desk, so it can run louder. |
| Thermal pressure | `ProcessInfo.thermalState` at serious or above. |
| Manual | Menu bar, hotkey, CLI or Shortcut; pins a profile until cleared or timed out. |

### 5.3 Workload library (built-in, editable)
Ready-made detectors, each mapped to a suggested profile:
- **Rust**: `cargo`, `rustc`, `rust-analyzer` (when it is above 150% CPU).
- **Swift/Xcode**: `swift-frontend`, `swift-build`, `xcodebuild`, `clang`, `ld`, `ld64`.
- **C/C++**: `clang`, `cc1plus`, `make`, `ninja`, `cmake`.
- **JS/TS**: `node`, `bun` or `deno` above 150% CPU for a sustained period (`tsc`, `webpack`, `vite build`, `next build`).
- **Go/Java**: `go build`, `compile`, `java`/`gradle` above 200%.
- **Containers/VMs**: `com.apple.Virtualization.VirtualMachine`, `qemu-*`, Docker/OrbStack VM processes above 200%.
- **Local AI**: `ollama`, `llama-server`, `mlx`/python above a high GPU load. GPU-weighted, so the curve source is GPU clusters.
- **Media/3D**: `ffmpeg`, `HandBrakeCLI`, `Compressor`, `Blender`, `Final Cut Pro` export.
- **Generic heavy**: any process above 400% CPU for 20 s ("something is working hard").

Detection is done in the daemon with `proc_listpids` and `proc_pidinfo`. It samples every 2 s, computes per-process CPU deltas, and builds the parent→child tree. This costs roughly 0.1% CPU.

### 5.3a Stacking: profiles + modifiers (decided 2026-12-10)

Several workloads often run at once (Docker + a Rust build + an Xcode build), so a workload is **not** a profile that replaces the active one. Instead:

- **Exactly one base profile** is active. It is chosen manually or by base rules: power, time, clamshell.
- **Any number of modifiers** stack on top. A modifier is a workload, boost, call or thermal pressure. Each has:
  - `curveOffset` °C: the curve reads the temperature as this much hotter, so the fans ramp earlier.
  - `addPercent`: added to the curve's output.
  - `minPercent`: a speed floor.
  - `maxPercent`: a speed cap, e.g. during calls.
  - A **cooldown**.
- **Combining:** offsets and additions **sum** (capped at 20 °C / +50 %), minimums take the **highest**, caps take the **lowest**. Safety (emergency → 100 %) overrides everything, including caps.
- **Cooldown:** after a modifier's trigger ends, it stays in effect until the **temperature drops below a target** (`untilBelowCelsius` on a source) **or a timeout** (`maxSeconds`), whichever comes first, and always for at least `minSeconds`. If it re-triggers during cooldown, it becomes active again.
- If the base profile leaves a fan to macOS ("Apple Auto") and a modifier raises speed, the daemon takes the fan over using the Balanced curve as a fallback.
- Built-in modifiers so far:
  - `boost`: min 100 %, timed.
  - `build`: min 25 %, ramps 8 °C earlier, cools down until below 60 °C, for 20–120 s.
  - `call`: cap 30 %.
- Modifiers are switched on by workload detection, by automation rules, or by hand (`fanctl mod build on|off`, so a script can wrap a build). A modifier that only caps the fans (`call`) ends at once; one that raises them cools down first.

Implemented and unit-tested in `ThermalCore` (`Modifier.swift`, `Controller.swift`).

### 5.4 Smart behaviours
- **Pre-emptive ramp**: when a workload trigger fires, fans start ramping *before* temperatures rise. Apple's controller reacts late, and Apple Silicon throttles quietly, so cooling early keeps clocks up during a long `cargo build`.
- **Cool-down tail**: after a workload ends, the profile is held for N s (default 45 s), then ramps down slowly. This stops on/off flapping between incremental builds.
- **Debounce**: a trigger must stay true for T s to activate and false for T₂ s to deactivate.
- **Rule resolution**: base rules pick one profile (highest priority wins). Workload rules switch modifiers, which stack (§5.3a).
- **"Why?" transparency**: the menu bar always says, for example, *Build because cargo (rustc ×10, 870% CPU) · cool-down 32 s*.
- **Learn mode**: busy processes (≥ 150 % CPU for a minute in total) that no rule knows are suggested as workloads ("Add `zig` as a build workload?"), in the Control page and `fanctl learn`. Interpreters are named by their script only when it looks like a plain tool name, and suggestions are shown to administrators only.

### 5.5 Example workflow configuration
1. `Call` (priority 100): camera or mic in use → Silent, cap 2500 RPM.
2. `Build` (90): the Rust, Swift, C/C++ or JS workloads → Build profile, 45 s tail.
3. `AI` (85): the Local AI workload → Performance, curve on GPU.
4. `Night` (50): 22:00–08:00 on battery → Silent.
5. `Desk` (40): clamshell and on AC → Balanced+.
6. Default → Balanced.

## 6. Safety

- When the daemon exits (SIGTERM, a crash via a signal handler, or uninstall), it **restores every fan to Auto** (`F{n}Md = 0`, clears `Ftst`).
- The daemon runs a sensor sanity check every tick. If sensor reads fail or values are impossible for more than 5 s, it falls back to Auto.
- Emergency override: if any CPU or GPU sensor (the single hottest, never an average) reads at least the threshold (default 100 °C), fans go to max until it is below the release temperature (default 90 °C). Both are in `config.safety`.
- On sleep/wake, the daemon re-applies its state after wake, because the SMC resets.
- Conflict detection: it warns if another fan controller (e.g. Macs Fan Control) has the SMC open or keeps overwriting targets.
- XPC: anyone may read status; changes require root or an admin account. Unsigned builds don't check the client's code signature. Push subscriptions are limited per user.
- Crash guard: a C signal handler (SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE, on its own stack) writes every fan's mode key and `Ftst` back to 0 before the process dies.
- Self-check (`fanctl doctor`, and automatically after each macOS update): unlock, spin every fan to 50 %, hand back, and confirm macOS has the fans again. The app warns if it fails.
- **Verified 2026-12-10, crash recovery (`kill -9` while both fans were pinned at 40 %):**
  - The SMC does **not** reset fans when the daemon's connection dies; both were still `Md=1`.
  - launchd restarted the daemon within seconds (ThrottleInterval 5 s). Its startup release returned both fans to macOS (mode 3, `Ftst=0`).
  - Manual pins and manual modifiers are saved (`state.json`) and restored after a daemon restart within the same boot, unless the daemon crashed three times in five minutes (then it starts clean, so a pin that triggers a crash can't loop).
- **Verified 2026-12-10, live behaviour:**
  - Balanced engages after the 5 s warm-up and holds the fans at minimum for the 60 s grace before a single clean release.
  - Boost reaches about 5760 RPM within about 10 s, unlock included.
  - The build modifier holds 25 % (about 2450 RPM) and cools down for its 20 s minimum.
  - The daemon idles at 0.0 % CPU and about 9 MB RSS.

## 7. UX

**Menu bar item**
- Configurable label: icon only, a hottest temperature, a fan RPM, or both, plus a tiny live sparkline option.
- Popover: each fan (RPM bar plus its mode), a profile switcher (segmented control or list), the active rule ("Silent, because: on battery"), a quick boost button (Max for 5/15/60 min), and *Open Draft…*.

MFC's own menu bar, for reference: an icon plus one temperature ("40°C"). Its menu offers Show app, each fan with a submenu (Auto / constant / sensor-based), presets (Automatic, Full blast), Preferences…, More, and Quit. Ours keeps that fast path (fans with inline mode menus, one-click profile list, Quit) as a native menu-style popover, and adds the "why" line and the boost timer.

**Main window (sidebar navigation)**
- **Dashboard**: live graphs (temps, RPM, power) for the last 10 min or 1 h, and a "hottest sensors" list.
- **Fans**: per-fan cards with the mode picker and an inline curve editor. The editor shows a live operating-point dot (current temp → current RPM) and has a "Test" button that previews the curve for 30 s.
- **Sensors**: rename, hide or favorite sensors, build composite groups, and search.
- **Profiles**: list, duplicate, hotkey, import/export.
- **Rules**: an ordered list with drag-to-reorder and a "currently matching" indicator.
- **Settings**: launch at login, units (°C/°F, RPM or %), update interval, safety thresholds, helper status (install/uninstall/reinstall).

**Settings parity with Macs Fan Control (from its preference panes), plus what we add**

| MFC setting | Ours |
|---|---|
| Autostart minimized at login | Launch at login (`SMAppService.mainApp`). It always starts in the menu bar. |
| Show icon in Dock | Same toggle, switching between `.accessory` and `.regular` activation policy. |
| Check for updates | GitHub releases (no in-app updater yet). |
| Language | English first; strings live in a String Catalog so translation is possible later. |
| Read temperatures of NVMe/SATA drives (+ external Thunderbolt) | Internal SSD through the SMC/HID sensor, and external drives through the NVMe/SMART IOKit user client. Both are toggles. |
| eGPU temperatures | N/A on Apple Silicon. |
| Fahrenheit | °C or °F. |
| Precise display (45.4) | Choose 0 or 1 decimal places. |
| Menu bar: icon style, one fan, one sensor | **Composable label**: any number of items (icon, sensor, fan RPM or %, active profile glyph, sparkline). Monochrome or colored icon; the icon can tint by temperature and spin at a speed proportional to RPM. |
| Sensor list | Rename, hide, favorite, group, choose the sort order, and assign per-sensor alert thresholds. |


**Extras**
- `thermal://` links for Shortcuts and launchers (`boost?minutes=15`, `profile/<id>`, `modifier/<id>/on`, `open/<page>`); fan-changing links are off until allowed in Settings. (App Intents need Xcode's metadata processor, which the Command Line Tools lack.)
- `fanctl status | fans | sensors | set <fan> auto|<rpm>|<pct> | profile <name> | boost 15m | watch`.
- A notification when the temperature emergency override kicks in.

## 8. Build and distribution

- Swift 6, SwiftUI, minimum macOS 14 (MenuBarExtra and SMAppService).
- Builds with the Command Line Tools alone (no Xcode needed): a SwiftPM package, plus `Scripts/bundle-app.sh`, which assembles and signs `Thermal.app`.
- From source: `Scripts/install.sh` builds, then (with sudo) copies the daemon to `/Library/PrivilegedHelperTools/nl.ottersoftware.thermal.daemon`, its plist to `/Library/LaunchDaemons`, `fanctl` to `/usr/local/bin`, and the app to `/Applications`. Binaries are ad-hoc signed.
- Releases: `Scripts/make-pkg.sh` builds `Thermal-<version>.pkg` (app, daemon, plist, `fanctl`, `thermal-uninstall`; the postinstall script loads the daemon). The GitHub release workflow builds it on a version tag; with Developer ID secrets set it signs (hardened runtime), notarizes and staples, otherwise it publishes the unsigned package.
- Later, with a Developer ID: register the daemon with `SMAppService.daemon` from inside the app (approved in System Settings › Login Items) and verify the client's code signature on XPC connections.

## 10. Performance budget: invisible in the background

Goal: Thermal should never show up in Activity Monitor.

**Measured costs (M4 Pro, `fanctl diag bench`).** An SMC key read is a round trip to the SMC coprocessor, roughly 100–180 µs of wall time, most of it spent waiting rather than computing.

| Read | Keys | Wall/tick | CPU/tick |
|---|---|---|---|
| First version: all T* keys + a new HID client every tick | 310 + HID | 130–150 ms | ~13 ms |
| Full read (only when a UI asks for detail; cached 2 s) | 310 + HID | 125 ms | 5.9 ms |
| **Control read (default config)** | **38** | **7.6 ms** | **0.68 ms** |
| HID pass alone (avoided unless a curve uses `die`) | 0 + HID | 80 ms | 2.3 ms |

**Rules the daemon follows:**
- **Read only what control needs.** The config's sources determine a read plan (`ThermalConfig.sensorNeed`).
  - CPU uses the SMC's per-cluster aggregate keys (`Tpx*`/`Tex*`), which track the max of the ~110 per-core keys.
  - HID is read only if a curve uses it.
- **Batch reads in C.** No allocation per key. The HID client and its names are cached.
- **Adaptive tick.** 3 s while macOS has the fans and the hotspot is more than 8 °C below every curve start (and 15 °C below the safety trigger). Otherwise 1 s. Timer leeway is 10 %, so macOS can coalesce wakeups.
- **Lazy status.** Nothing is assembled unless a client asks. The menu bar gets a summary, and the 310-sensor read happens only for `detail`.
- **No idle SMC traffic beyond the sensor plan.** The `Ftst` state is tracked in memory.
- **Logging only on events**, never per tick.
- **Result:** about 0.02 % of one core while idle, about 0.07 % while controlling.

**Rules for later phases:**
- **Menu bar app (Phase 2):**
  - It uses no CPU while its menu is closed, apart from a summary status every 3 s for the label (or none if the label shows only the icon).
  - Detail polling happens only while the window is visible. It stops when the window is hidden or occluded (`NSWindow.occlusionState`).
  - There are no animations while hidden, and graphs redraw only when visible.
  - The app quits nothing and owns nothing, because the daemon does the work. Quitting the app costs nothing.
- **Workload detection (Phase 4):**
  - GUI apps: `NSWorkspace` launch/terminate notifications (event-driven, no cost while idle).
  - CLI processes (cargo, rustc, docker): one `proc_listpids` pass every 3 s that looks only at *new* PIDs' names (`proc_name`). Per-process CPU sampling (`proc_pidinfo`) runs only for the few processes that match.
- **History graphs:** a fixed-size ring buffer in the daemon, filled from the control read. No extra sensor reads.

## 9. Phased plan

| Phase | Deliverable | Exit criteria |
|---|---|---|
| 0. Spike | `fanctl` debug CLI: dump all SMC keys, list fans and temps; as root, set fan 0 to a fixed RPM and restore it | Confirmed write sequence on this M4 Pro / macOS 27 |
| 1. Core | SMCKit, ThermalCore (model, controller, modifiers, catalog; 26 tests), `thermald` (fan driver, XPC, sleep/wake, signals, config), `fanctl` client, install scripts | Fans follow the Balanced curve; `boost`/`mod` stack; kill -9 the daemon and fans return to auto |
| ✅ 1 done (2026-12-10) | Polish done 2026-12-10: fans ease down (5 %/s) after boost/grace/modifiers; cooldowns read "until < 60 °C or 1m55s"; engage delay, grace and ramp-down are in `config.timing` and Settings | |
| ✅ 2. App (2026-12-10) | Menu bar app (AppKit status item + SwiftUI popover/window), push updates from the daemon, overview with history, sensors by category, settings | Daily-usable replacement for basic MFC use |
| ✅ 3. Curves and profiles (2026-12-10) | Curve editor (drag/add/remove points, live operating point, advanced response), per-fan or linked modes, unlimited profiles, duplicate/delete, import/export | Feature parity or better than paid MFC. Hands-on check pending |
| ✅ 4. Automation | Rules engine, process/workload detector and library, call detection, cool-down tail, boost timer | `cargo build` switches to Build within 4 s and returns 45 s after it ends |
| ✅ 5. Integrations | `fanctl` complete, `thermal://` links for Shortcuts, global hotkeys, notifications | Profile switch from Shortcuts and the terminal |
| ✅ 6. Polish | History graphs (persisted 24 h ring buffer), conflict detection, learn mode, icon, self-check, bench | — |
| ✅ 0.3.0 | First public release: GPL-3.0, `.pkg` installer, CI and release workflows | — |

Testing note: **quit Macs Fan Control** while testing, because two controllers will fight over the SMC.
