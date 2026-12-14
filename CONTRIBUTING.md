# Contributing

Thanks for helping. Thermal is a small, one-person project; issues and pull requests are welcome.

## Before you start

- **Bugs:** open an issue with your Mac model, macOS version and the output of `fanctl doctor`
  (and `fanctl status` if relevant). The daemon log is at `/Library/Logs/Thermal/thermald.log`.
- **Features:** open an issue first for anything bigger than a small fix, so we can agree on
  the approach before you spend time on it.
- **Security issues:** see [SECURITY.md](SECURITY.md); please don't file them publicly.

## Building

Requirements: an Apple Silicon Mac, macOS 14 or later, Swift 6 (Xcode or the Command Line Tools).

```sh
swift build                 # debug build
Scripts/test.sh             # unit tests (also works with the Command Line Tools only)
Scripts/lint.sh             # SwiftFormat + SwiftLint + ShellCheck + actionlint (CI runs this)
Scripts/lint.sh --fix       # format the code and apply SwiftLint's autocorrections
Scripts/install.sh          # build and install everything (asks for sudo)
Scripts/bundle-app.sh --install   # rebuild and reinstall only the menu bar app
```

## Guidelines

- Keep control logic in `ThermalCore`: it is pure (no I/O, time passed in) and unit-tested.
  New behaviour there needs tests (`Tests/ThermalCoreTests`).
- Fan safety comes first. Anything touching `thermald/FanDriver.swift` or the control loop must
  keep these true: never write a target below a fan's minimum; always hand fans back to macOS on
  exit, sleep and errors; the emergency override always wins.
- The daemon should stay invisible: check CPU use (`top -pid $(pgrep -f thermal.daemon)`) when
  you change the tick or the sensor or process scans.
- Match the existing style; keep comments about *why*.
- One topic per pull request, with a short description of what you tested on which Mac.

By contributing you agree that your contributions are licensed under the GPL-3.0 (see LICENSE).
