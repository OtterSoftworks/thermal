// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SMCKit
import ThermalCore

// `fanctl diag …`: direct SMC diagnostics and experiments (no daemon). See docs/fanctl.md.

nonisolated(unsafe) var interrupted: sig_atomic_t = 0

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
    for k in keys where prefix.map(k.hasPrefix) ?? true {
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
        if attempt == 1 || attempt.isMultiple(of: 10) { print("  attempt \(attempt): \(err)") }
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

// MARK: - Handoff experiment

/// Answers the open questions for the daemon design (docs/DESIGN.md §2):
///  1. With Ftst already 1, is a second fan's Md=1 accepted immediately?
///  2. Does Tg=0 in manual mode stop the fan (an "off" idle mode)?
///  3. A fan set back to Md=0 while Ftst stays 1: does macOS reclaim it (mode 3)?
///  4. Can that fan be re-taken quickly while Ftst is still 1?
func cmdHandoff(_ smc: SMC) {
    requireRoot()
    guard fanCount(smc) >= 2 else { print("needs 2 fans"); return }
    signal(SIGINT) { _ in interrupted = 1 }
    signal(SIGTERM) { _ in interrupted = 1 }

    func line() -> String {
        (0..<2).map { i in
            "F\(i): Ac=\(fmt(try? smc.readDouble("F\(i)Ac"), 0)) Tg=\(fmt(try? smc.readDouble("F\(i)Tg"), 0)) Md=\(fmt(try? smc.readDouble(modeKey(smc, i)), 0))"
        }.joined(separator: " | ") + " | Ftst=\(fmt(try? smc.readDouble("Ftst"), 0))"
    }
    func observe(_ seconds: Int) {
        for s in 1...seconds where interrupted == 0 {
            sleepInterruptibly(1)
            print("    +\(s)s  \(line())")
        }
    }
    func timeManual(_ fan: Int) -> Double? {
        let key = modeKey(smc, fan), t0 = Date()
        for _ in 0..<300 where interrupted == 0 {
            if (try? smc.write(key, value: 1)) != nil, (try? smc.readDouble(key)) == 1 { return Date().timeIntervalSince(t0) }
            usleep(100_000)
        }
        return nil
    }
    var results: [String] = []
    defer {
        print("\nRestoring automatic control:")
        restoreAuto(smc, fans: [0, 1], clearFtst: true)
        sleepInterruptibly(3)
        print("    \(line())")
        print("\nRESULTS")
        results.forEach { print("  • \($0)") }
    }

    print("Start: \(line())")
    print("\n[1] Unlock fan 0, hold 2500 RPM")
    do { _ = try enterManual(smc, fan: 0, forceUnlock: false) } catch { print("  failed: \(error)"); return }
    try? smc.write("F0Tg", value: 2500)
    observe(4)

    print("\n[2] Fan 1 → manual while Ftst is already 1")
    if let t = timeManual(1) {
        results.append(String(format: "Second fan accepted Md=1 after %.1f s with Ftst already set", t))
        try? smc.write("F1Tg", value: 2500)
        observe(3)
    } else { results.append("Second fan did NOT accept Md=1 within 30 s"); return }

    print("\n[3] Fan 0 target 0 RPM while in manual mode")
    try? smc.write("F0Tg", value: 0)
    observe(6)
    let ac3 = (try? smc.readDouble("F0Ac")) ?? -1
    results.append("Tg=0 in manual mode → fan 0 at \(fmt(ac3, 0)) RPM after 6 s (\(ac3 < 100 ? "fan stops: 'off' works" : "clamped, cannot stop"))")

    print("\n[4] Fan 0 → Md=0 (Tg=0) while fan 1 stays manual and Ftst=1")
    try? smc.write("F0Tg", value: 2500)
    sleepInterruptibly(3)
    try? smc.write(modeKey(smc, 0), value: 0)
    try? smc.write("F0Tg", value: 0)
    observe(8)
    let md4 = (try? smc.readDouble(modeKey(smc, 0))) ?? -1
    results.append("Released fan 0 with Ftst=1 → mode \(fmt(md4, 0)) after 8 s (\(md4 == 3 ? "macOS reclaimed it" : "NOT reclaimed by macOS"))")

    print("\n[5] Re-take fan 0 while Ftst is still 1")
    if let t = timeManual(0) {
        results.append(String(format: "Re-taking fan 0 took %.1f s with Ftst still set", t))
        try? smc.write("F0Tg", value: 2500)
        observe(2)
    } else { results.append("Could NOT re-take fan 0 within 30 s") }
}

func runDiag(_ args: [String]) {
    guard let cmd = args.first else { diagUsage() }
    let rest = Array(args.dropFirst())
    let smc: SMC
    do { smc = try SMC() } catch { fputs("\(error)\n", stderr); exit(1) }
    switch cmd {
    case "fans": cmdFans(smc)
    case "temps": cmdTemps(smc, all: rest.contains("--all"))
    case "keys": cmdKeys(smc, prefix: rest.first)
    case "read":
        guard let k = rest.first else { diagUsage() }
        do {
            let v = try smc.read(k)
            print("\(k) [\(v.info.type)] \(v.info.size)B = \(fmt(v.doubleValue, 3))  (\(v.hex))")
        } catch { print(error); exit(1) }
    case "write":
        requireRoot()
        guard rest.count == 2, let val = Double(rest[1]) else { diagUsage() }
        do { try smc.write(rest[0], value: val); print("ok, \(rest[0]) now = \(fmt(try? smc.readDouble(rest[0]), 3))") }
        catch { print(error); exit(1) }
    case "test":
        let pos = rest.filter { !$0.hasPrefix("--") }
        guard pos.count >= 2, let fan = Int(pos[0]), let rpm = Double(pos[1]) else { diagUsage() }
        cmdTest(smc, fan: fan, rpm: rpm, seconds: pos.count > 2 ? Int(pos[2]) ?? 10 : 10, forceUnlock: rest.contains("--unlock"))
    case "handoff": cmdHandoff(smc)
    case "bench": cmdMicroBench()
    case "aggr": cmdAggregates(seconds: Int(rest.first ?? "") ?? 20)
    case "procbench": cmdProcBench()
    case "auto":
        requireRoot()
        restoreAuto(smc, fans: Array(0..<fanCount(smc)), clearFtst: true)
    default: diagUsage()
    }
}

func diagUsage() -> Never {
    print("""
    fanctl diag: direct SMC access (bypasses the daemon; stop it first for write tests)

      diag fans                       Fans and their SMC keys
      diag temps [--all]              Raw temperature keys + HID sensors
      diag keys [PREFIX]              Dump SMC keys
      diag read KEY | write KEY VALUE (root)
      diag test FAN RPM [SECONDS] [--unlock]   Hold one fan, then restore (root)
      diag handoff                    Multi-fan / release / 0 RPM experiment (root)
      diag auto                       Hand all fans back to macOS (root)
      diag bench | aggr [SECONDS] | procbench   Timing of SMC reads, aggregates, process scan
    """)
    exit(2)
}

// MARK: - Benchmark

/// Wall time and CPU time (µs) per call.
func measure(_ n: Int, _ body: () -> Void) -> (wall: Double, cpu: Double) {
    let w0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), c0 = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
    for _ in 0..<n { body() }
    let w1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), c1 = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
    return (Double(w1 - w0) / Double(n) / 1000, Double(c1 - c0) / Double(n) / 1000)
}

func cmdMicroBench() {
    guard let reader = try? SensorReader() else { print("cannot open SMC"); return }
    let control = reader.plan(for: ThermalConfig.default.sensorNeed)
    var need = SensorNeed(); need.groups = ["die"]
    let hidOnly = reader.plan(for: need)
    _ = reader.read(reader.fullPlan) // warm up (creates the cached HID client)
    print("plan                     keys  HID   wall/tick   CPU/tick   CPU at 1 Hz")
    for (name, plan) in [("full (UI open)", reader.fullPlan), ("control (default config)", control), ("HID only", hidOnly)] {
        let m = measure(40) { _ = reader.read(plan) }
        print(name.padding(toLength: 24, withPad: " ", startingAt: 0)
            + String(format: " %4d  %@  %7.2f ms  %7.2f ms   %6.3f %%", plan.smcKeyCount, plan.readsHID ? "yes" : "no ", m.wall / 1000, m.cpu / 1000, m.cpu / 10_000))
    }
}

/// Compares per-cluster aggregate keys (Tpx*, Tex*) against the max over all sensors.
func cmdAggregates(seconds: Int) {
    guard let reader = try? SensorReader() else { return }
    signal(SIGINT) { _ in interrupted = 1 }
    func mx(_ snap: SensorSnapshot, _ f: (String) -> Bool) -> Double {
        snap.readings.filter { f($0.id) }.map(\.celsius).max() ?? .nan
    }
    print("  t   P all  Tpx*   E all  Tex*   GPU all  GPU odd-pairs")
    for t in 0..<seconds where interrupted == 0 {
        let s = reader.read(reader.fullPlan)
        let gpu = s.readings.filter { $0.group == "gpu" }.sorted { $0.id < $1.id }
        let gpuOdd = stride(from: 1, to: gpu.count, by: 2).map { gpu[$0].celsius }.max() ?? .nan
        print(String(format: "%3d  %5.1f  %5.1f   %5.1f  %5.1f   %5.1f   %5.1f", t,
                     mx(s) { $0.hasPrefix("smc:Tp") && !$0.hasPrefix("smc:Tpx") }, mx(s) { $0.hasPrefix("smc:Tpx") },
                     mx(s) { $0.hasPrefix("smc:Te") && !$0.hasPrefix("smc:Tex") }, mx(s) { $0.hasPrefix("smc:Tex") },
                     gpu.map(\.celsius).max() ?? .nan, gpuOdd))
        sleepInterruptibly(1)
    }
}

/// `fanctl diag procbench`: cost of one process scan + workload detection.
func cmdProcBench() {
    let sampler = ProcessSampler()
    var detector = WorkloadDetector()
    let rules = BuiltIn.workloads
    var scanNs: UInt64 = 0, detectNs: UInt64 = 0, n = 0
    let usage0 = rusageCPU()
    for i in 0..<50 {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let samples = sampler.sample()
        let t1 = DispatchTime.now().uptimeNanoseconds
        detector.update(samples, rules: rules, now: Double(i) * 2)
        let t2 = DispatchTime.now().uptimeNanoseconds
        scanNs += t1 - t0; detectNs += t2 - t1; n = samples.count
    }
    let cpu = rusageCPU() - usage0
    print(String(format: "%d processes: scan %.2f ms, detect %.2f ms, total CPU %.2f ms per scan",
                 n, Double(scanNs) / 50e6, Double(detectNs) / 50e6, cpu / 50 * 1000))
}

private func rusageCPU() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
}
