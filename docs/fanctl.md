# fanctl reference

`fanctl` is the command line side of Thermal. Commands that change something need an admin
account (the daemon checks); reading is open to every user. `fanctl help` prints a short
version of this page. Invalid input is an error (exit status 1); a usage error exits with 2.

**Durations** are `90s`, `15m`, `1h` or `1.5h`; a bare number means minutes; at most 24 h.

## Status

| Command | What it does |
|---|---|
| `fanctl` / `fanctl status` | Fans, temperature groups, the active profile and why |
| `fanctl status --json` / `fanctl --json` | The full status as JSON, including every sensor |
| `fanctl watch` | The status, refreshed every second (Ctrl-C to quit) |
| `fanctl history [DURATION] [--json]` | Means, peaks, fan use and sparklines; default 1h |
| `fanctl --version` | fanctl's and the daemon's version; flags a mismatch |

## Profiles and curves

| Command | What it does |
|---|---|
| `fanctl profiles [--json]` | Profiles (● = active) and modifiers with their effect |
| `fanctl profile ID` | Switch the base profile: `apple`, `silent`, `balanced`, `performance`, `max` or your own |
| `fanctl profile new NAME [--from ID]` | Copy a profile (default `balanced`); its id is the name in lowercase with dashes |
| `fanctl profile delete ID` | Delete one of your own profiles (not the active one) |
| `fanctl curve ID [--fan N] [--json]` | Show a profile's curve(s), also as text to edit |
| `fanctl curve ID set POINTS [--fan N]` | Replace the curve points of your own profile, e.g. `60:0,70:25,85:65,95:100` (°C:percent, 20–110 °C, at least 1 °C apart) |

Built-in profiles can't be edited: copy one first with `fanctl profile new`.

## Fans, boost and modifiers

| Command | What it does |
|---|---|
| `fanctl set FAN\|all auto` | Hand the fan to macOS |
| `fanctl set FAN\|all 55%` | Pin to a percentage of the fan's range |
| `fanctl set FAN\|all 3000rpm` | Pin to a speed (converted to a percentage, clamped to the range) |
| `fanctl set FAN\|all clear` | Remove the pin: follow the profile again |
| `fanctl boost [DURATION\|off]` | Full speed for a while (default 10m) |
| `fanctl mod ID on [DURATION]` | Switch a modifier on (until switched off, or for the duration) |
| `fanctl mod ID off` | Switch it off; its cooldown still applies |

Pins and hand-switched modifiers survive a daemon restart, not a reboot.

## Automation

| Command | What it does |
|---|---|
| `fanctl workloads [--json]` | Workload detection rules and what matches now |
| `fanctl workload ID on\|off` | Enable or disable a detection rule |
| `fanctl rules [--json]` | Automation rules, which conditions hold, what matches |
| `fanctl rule ID on\|off` | Enable or disable an automation rule |
| `fanctl learn` | Busy processes that no workload rule knows |
| `fanctl learn add NAME [MODIFIER]` | Add one to a workload rule (default modifier `build`) |
| `fanctl learn dismiss NAME` | Stop suggesting it |

## Configuration

| Command | What it does |
|---|---|
| `fanctl config get` | Print the daemon's config (JSON) |
| `fanctl config set FILE` | Replace it; out-of-range values are clamped, invalid configs rejected |

The config lives in `/Library/Application Support/Thermal/config.json`. If the daemon can't read
it (damaged, or written by a newer Thermal), it keeps it as `config.invalid-<time>.json`, runs on
the defaults and says so in `fanctl doctor` and the app.

## Checks and experiments

| Command | What it does |
|---|---|
| `fanctl doctor` | Checks daemon, version, sensors and fan control (spins the fans for ~15 s) |
| `fanctl doctor --last` | The last self-check's result, without running one |
| `fanctl bench [--minutes N] [--profile ID]` | The same CPU load under Apple Auto and a profile; compares temperatures and fan use |
| `fanctl fanmap [--seconds N]` | Which sensors each fan cools (~5 min, loud) |
| `fanctl sensors [--all]` | Sensor groups read directly from the SMC (no daemon); `--all` lists every sensor |

## Low-level diagnostics (`fanctl diag`)

These talk to the SMC directly and bypass the daemon. Writing needs root; stop the daemon first
for write tests (`sudo launchctl bootout system/nl.ottersoftware.thermal.daemon`).

| Command | What it does |
|---|---|
| `fanctl diag fans` | Fans and their SMC keys |
| `fanctl diag temps [--all]` | Raw temperature keys and HID sensors |
| `fanctl diag keys [PREFIX]` | Dump SMC keys |
| `fanctl diag read KEY` | Read one key |
| `sudo fanctl diag write KEY VALUE` | Write one key |
| `sudo fanctl diag test FAN RPM [SECONDS] [--unlock]` | Hold one fan at a speed, then restore |
| `sudo fanctl diag handoff` | Multi-fan, release and 0 RPM experiment |
| `sudo fanctl diag auto` | Hand all fans back to macOS |
| `fanctl diag bench` / `aggr [SECONDS]` / `procbench` | Timing of SMC reads, aggregates and the process scan |

## URLs

The app handles `thermal://` links (Shortcuts "Open URL", `open`, launchers). Links that change
the fans only work when "Allow thermal:// links to change the fans" is on in the app's settings (off by default; `thermal://open` always works).

`thermal://boost[?minutes=15]` · `thermal://boost/off` · `thermal://boost/toggle` ·
`thermal://profile/ID` · `thermal://profile/next` · `thermal://modifier/ID/on[?minutes=30]` ·
`thermal://modifier/ID/off` · `thermal://pins/clear` · `thermal://open[/overview|sensors|control|settings]`
