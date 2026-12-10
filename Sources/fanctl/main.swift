import Foundation
import SMCKit

// Phase 0 diagnostic CLI: inspect the SMC and prove the fan write sequence.

nonisolated(unsafe) var interrupted: sig_atomic_t = 0

func usage() -> Never {
    print("""
    fanctl: Phase 0 SMC diagnostics

      fanctl fans                     List fans and their keys
      fanctl temps [--all]            Temperatures (SMC T* keys + HID sensors)
      fanctl keys [PREFIX]            Dump SMC keys (type, size, value)
      fanctl read KEY                 Read one key
      fanctl write KEY VALUE          Write a numeric value (root)
      fanctl test FAN RPM [SECONDS] [--unlock]
                                      Set FAN to RPM for SECONDS (default 10), then restore auto (root)
      fanctl auto                     Return all fans to automatic: mode 0, target 0, Ftst 0 (root)
    """)
    exit(2)
}

func fmt(_ d: Double?, _ digits: Int = 1) -> String {
    guard let d else { return "-" }
    return String(format: "%.\(digits)f", d)
}

func requireRoot() {
    guard geteuid() == 0 else {
        fputs("This command needs root: run it with sudo.\n", stderr)
        exit(1)
    }
}

func fanCount(_ smc: SMC) -> Int { Int((try? smc.readDouble("FNum")) ?? 0) }

func cmdFans(_ smc: SMC) {
    let n = fanCount(smc)
    print("FNum = \(n)")
    for key in ["Ftst", "FS! "] where smc.exists(key) {
        let v = try? smc.read(key)
        print("\(key) = \(fmt(v?.doubleValue, 0)) [\(v?.info.type ?? "?")]")
    }
    for i in 0..<n {
        print("\nFan \(i)")
        for suffix in ["Ac", "Tg", "Mn", "Mx", "Md", "Sf", "ID"] {
            let key = "F\(i)\(suffix)"
            guard smc.exists(key) else { continue }
            do {
                let v = try smc.read(key)
                print("  \(key) = \(fmt(v.doubleValue).padding(toLength: 9, withPad: " ", startingAt: 0)) [\(v.info.type), \(v.info.size)B, attr 0x\(String(v.info.attributes, radix: 16))]  \(v.hex)")
            } catch { print("  \(key): \(error)") }
        }
    }
}

func cmdTemps(_ smc: SMC, all: Bool) {
    print("SMC temperature keys:")
    let keys = (try? smc.allKeys()) ?? []
    var shown = 0
    for k in keys where k.hasPrefix("T") {
        guard let v = try? smc.read(k), let d = v.doubleValue else { continue }
        guard all || (d > 5 && d < 130) else { continue }
        print("  \(k)  \(fmt(d))°C  [\(v.info.type)]")
        shown += 1
    }
    print("  (\(shown) shown of \(keys.filter { $0.hasPrefix("T") }.count) T* keys)")

    print("\nHID thermal sensors:")
    let hid = HIDThermal.read().sorted { $0.name < $1.name }
    for t in hid { print("  \(t.name.padding(toLength: 28, withPad: " ", startingAt: 0)) \(fmt(t.celsius))°C") }
    if hid.isEmpty { print("  (none)") }
}

func cmdKeys(_ smc: SMC, prefix: String?) {
    let keys = (try? smc.allKeys()) ?? []
    print("#KEY = \(keys.count)")
    for k in keys where prefix == nil || k.hasPrefix(prefix!) {
        do {
            let v = try smc.read(k)
            print("\(k)  [\(v.info.type)] \(v.info.size)B  \(fmt(v.doubleValue, 2).padding(toLength: 12, withPad: " ", startingAt: 0)) \(v.hex)")
        } catch { print("\(k)  \(error)") }
    }
}

/// Mode key for a fan: M5+ uses lowercase `F{n}md`, M1–M4 use `F{n}Md`.
func modeKey(_ smc: SMC, _ fan: Int) -> String {
    smc.exists("F\(fan)md") ? "F\(fan)md" : "F\(fan)Md"
}

func sleepInterruptibly(_ seconds: Double) {
    var left = Int(seconds * 10)
    while left > 0 && interrupted == 0 { usleep(100_000); left -= 1 }
}

/// Puts `fan` into manual mode, following the community-established sequence
/// (exelban/stats `unlockFanControl`, agoodkind/macos-smc-fan research):
///   1. Write mode = 1 directly (M1/M5 accept this; M3/M4 return 0x82 while in system mode 3).
///   2. Otherwise write Ftst = 1, wait ~3 s for thermalmonitord to yield,
///      then retry mode = 1 every 100 ms for up to 30 s.
/// Returns true if Ftst was set (so the caller must clear it on restore).
func enterManual(_ smc: SMC, fan: Int, forceUnlock: Bool) throws -> Bool {
    let md = modeKey(smc, fan)

    func tryMode() -> Error? {
        do {
            try smc.write(md, value: 1)
            return (try smc.readDouble(md)) == 1 ? nil : SMCError.smc(key: md, result: 0xFE)
        } catch { return error }
    }

    if !forceUnlock {
        guard let err = tryMode() else { print("  direct write \(md)=1 accepted (no unlock needed)"); return false }
        print("  direct write \(md)=1 rejected: \(err)")
    }
    guard smc.exists("Ftst") else {
        throw SMCError.smc(key: "Ftst", result: 0x84)
    }
    print("  writing Ftst = 1 (unlock), waiting 3 s for thermalmonitord to yield…")
    try smc.write("Ftst", value: 1)
    let t0 = Date()
    sleepInterruptibly(3)

    var lastError: Error?
    for attempt in 1...300 where interrupted == 0 {
        guard let err = tryMode() else {
            print(String(format: "  %@=1 accepted on attempt %d, %.1f s after unlock", md, attempt, Date().timeIntervalSince(t0)))
            return true
        }
        if attempt == 1 || attempt % 10 == 0 { print("  attempt \(attempt): \(err)") }
        lastError = err
        usleep(100_000)
    }
    // Set Ftst but never got manual mode: tell the caller to clear it.
    print("  giving up: \(lastError.map { "\($0)" } ?? "interrupted")")
    try? smc.write("Ftst", value: 0)
    throw lastError ?? SMCError.smc(key: md, result: 0xFF)
}

/// Hands fans back to macOS: mode 0 and target 0 per fan, then Ftst = 0.
/// thermalmonitord then reclaims the fan itself, so the mode reads 3 again shortly after.
/// (Mode 3 is a state the firmware reports, not a value we write.)
func restoreAuto(_ smc: SMC, fans: [Int], clearFtst: Bool) {
    for i in fans {
        let md = modeKey(smc, i)
        do { try smc.write(md, value: 0); print("  \(md) = 0") }
        catch { print("  \(md) restore failed: \(error)") }
        do { try smc.write("F\(i)Tg", value: 0); print("  F\(i)Tg = 0") }
        catch { print("  F\(i)Tg reset failed: \(error)") }
    }
    if clearFtst, smc.exists("Ftst") {
        do { try smc.write("Ftst", value: 0); print("  Ftst = 0") }
        catch { print("  Ftst restore failed: \(error)") }
    }
}

func cmdTest(_ smc: SMC, fan: Int, rpm: Double, seconds: Int, forceUnlock: Bool) {
    requireRoot()
    let n = fanCount(smc)
    guard fan >= 0 && fan < n else { fputs("Fan \(fan) does not exist (FNum = \(n)).\n", stderr); exit(1) }
    let mn = (try? smc.readDouble("F\(fan)Mn")) ?? 0
    let mx = (try? smc.readDouble("F\(fan)Mx")) ?? 0
    let target = mx > 0 ? min(max(rpm, mn), mx) : rpm
    print("Fan \(fan): min \(fmt(mn, 0)), max \(fmt(mx, 0)), target \(fmt(target, 0)) for \(seconds)s")

    signal(SIGINT) { _ in interrupted = 1 }
    signal(SIGTERM) { _ in interrupted = 1 }

    let md = modeKey(smc, fan)
    print("Before: \(md) = \(fmt(try? smc.readDouble(md), 0)), Ftst = \(fmt(try? smc.readDouble("Ftst"), 0))")
    var usedUnlock = false
    var tookControl = false
    defer {
        if tookControl {
            print("Restoring automatic control:")
            restoreAuto(smc, fans: [fan], clearFtst: usedUnlock)
            for t in [1, 3, 6] {
                usleep(t == 1 ? 1_000_000 : (t == 3 ? 2_000_000 : 3_000_000))
                print("  +\(t)s: Ac=\(fmt(try? smc.readDouble("F\(fan)Ac"), 0)) \(md)=\(fmt(try? smc.readDouble(md), 0)) Ftst=\(fmt(try? smc.readDouble("Ftst"), 0))")
            }
        }
    }

    print("Entering manual mode:")
    do { usedUnlock = try enterManual(smc, fan: fan, forceUnlock: forceUnlock); tookControl = true }
    catch { print("FAILED to enter manual mode: \(error)"); return }

    let tg = "F\(fan)Tg"
    do { try smc.write(tg, value: target); print("Wrote \(tg) = \(fmt(target, 0))") }
    catch { print("FAILED to write \(tg): \(error)"); return }

    var overrides = 0
    for s in 1...max(1, seconds) {
        for _ in 0..<10 where interrupted == 0 { usleep(100_000) }
        if interrupted != 0 { print("Interrupted."); break }
        let ac = try? smc.readDouble("F\(fan)Ac")
        let tgBack = try? smc.readDouble(tg)
        let mode = try? smc.readDouble(md)
        var note = ""
        if let tgBack, abs(tgBack - target) > 1 {
            overrides += 1
            note = "  <- target overridden, re-writing"
            try? smc.write(tg, value: target)
        }
        print("  t=\(s)s  Ac=\(fmt(ac, 0))  Tg=\(fmt(tgBack, 0))  \(md)=\(fmt(mode, 0))\(note)")
    }
    print("Done. Target overridden \(overrides) time(s) by another controller.")
}

// MARK: - Entry

var args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { usage() }
args.removeFirst()

let smc: SMC
do { smc = try SMC() } catch { fputs("\(error)\n", stderr); exit(1) }

switch cmd {
case "fans": cmdFans(smc)
case "temps": cmdTemps(smc, all: args.contains("--all"))
case "keys": cmdKeys(smc, prefix: args.first)
case "read":
    guard let k = args.first else { usage() }
    do {
        let v = try smc.read(k)
        print("\(k) [\(v.info.type)] \(v.info.size)B = \(fmt(v.doubleValue, 3))  (\(v.hex))")
    } catch { print(error); exit(1) }
case "write":
    requireRoot()
    guard args.count == 2, let val = Double(args[1]) else { usage() }
    do { try smc.write(args[0], value: val); print("ok, \(args[0]) now = \(fmt(try? smc.readDouble(args[0]), 3))") }
    catch { print(error); exit(1) }
case "test":
    let unlock = args.contains("--unlock")
    let pos = args.filter { !$0.hasPrefix("--") }
    guard pos.count >= 2, let fan = Int(pos[0]), let rpm = Double(pos[1]) else { usage() }
    cmdTest(smc, fan: fan, rpm: rpm, seconds: pos.count > 2 ? Int(pos[2]) ?? 10 : 10, forceUnlock: unlock)
case "auto":
    requireRoot()
    restoreAuto(smc, fans: Array(0..<fanCount(smc)), clearFtst: true)
default: usage()
}
