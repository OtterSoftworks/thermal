# Security policy

Thermal installs a daemon that runs as root and writes to the System Management Controller, so
security reports are taken seriously.

## Reporting a vulnerability

Please report privately, not in a public issue:

- **GitHub:** [Report a vulnerability](https://github.com/OtterSoftworks/thermal/security/advisories/new)
  (private vulnerability reporting), or
- **Email:** [opsec@ottersoftwa.re](mailto:opsec@ottersoftwa.re)

Include the Thermal version (`fanctl doctor` prints macOS and the daemon status), what an
attacker needs (local user? admin?), and steps or a proof of concept.

This is a one-person project, so handling is best effort: expect an acknowledgement within a
week. Fixes ship in a new release with credit in the changelog, unless you prefer otherwise.
Please give a reasonable time to fix before disclosing publicly.

## Supported versions

Only the latest release gets security fixes.

## Security model, in short

- `thermald` (`nl.ottersoftware.thermal.daemon`) runs as root and is the only component that
  writes to the SMC. It listens on an XPC Mach service.
- Reading status, history and the config is open to every local user. That includes what the
  automation rules see (on battery, lid closed, which apps run, whether a call is active).
  Anything that changes behaviour (profiles, pins, modifiers, config, self-check) requires the
  caller to be in the `admin` group. Learn-mode suggestions, which can name other users' tools,
  are shown to administrators only. Requests are size-limited, validated and rate-limited per
  connection, so a local client can't stall the control loop.
- Signed releases accept XPC clients only when they are signed by the same Developer ID team as
  the daemon. Source builds are ad-hoc signed and have no team, so any process of an admin user
  can send changes there.
- Fan writes are always clamped to each fan's minimum and maximum, and the emergency override
  (all fans to maximum when the hottest CPU or GPU sensor reaches the limit) cannot be disabled
  through the API. Modifier caps give way as the temperature nears that limit.
- If the daemon exits, crashes or hangs, fans go back to macOS control (signal handlers, a crash
  handler, a watchdog thread, and a release at every start before anything else).

In scope: privilege escalation, bypassing the admin check, making fans stop or stay below a safe
speed under load, leaking other users' data, crashes of the daemon from a local client.
Out of scope: anything that requires root already, and attacks on macOS itself.
