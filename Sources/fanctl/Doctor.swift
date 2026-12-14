// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import CSMC
import Foundation
import SMCKit
import ThermalCore

// MARK: - doctor

/// `fanctl doctor [--last]`: quick local checks, then the daemon's live self-check (the fans
/// spin up for ~15 s and are handed back to macOS). `--last` only shows the last report.
func cmdDoctor(_ args: [String]) throws {
    print("Thermal doctor\n")
    func line(_ ok: Bool?, _ name: String, _ detail: String) {
        let mark = ok.map { $0 ? "✓" : "✗" } ?? "·"
        print("  \(mark) " + name.padding(toLength: 22, withPad: " ", startingAt: 0) + detail)
    }
    line(nil, "macOS", ProcessInfo.processInfo.operatingSystemVersionString)
    var arch = utsname()
    uname(&arch)
    let machine = withUnsafePointer(to: &arch.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
    line(machine == "arm64", "Apple Silicon", machine == "arm64" ? "yes" : "no (\(machine)): Thermal supports Apple Silicon only")
    do {
        let smc = try SMC()
        let fans = Int((try? smc.readDouble("FNum")) ?? 0)
        line(fans > 0, "SMC", "readable; \(fans) fan(s)")
    } catch {
        line(false, "SMC", "not readable: \(error)")
    }

    let st: ThermalStatus
    do { st = try DaemonClient.status() } catch {
        line(false, "Daemon", "\(error)")
        exit(1)
    }
    line(true, "Daemon", "running; profile \(st.profileName)")
    if let note = ThermalVersion.mismatch(daemon: st.daemonVersion) {
        line(false, "Version", note)
    } else {
        line(true, "Version", "\(ThermalVersion.current) (daemon, fanctl)")
    }
    if let c = st.conflicts, !c.isEmpty { line(false, "Other fan tools", c.joined(separator: ", ")) }
    if let notice = st.configNotice { line(false, "Settings", notice) }

    if !args.contains("--last") {
        do { try DaemonClient.perform(.runSelfTest) } catch {
            print("\n  Could not start the self-check: \(error)")
            if let r = st.selfTest { print("  Showing the last one instead.\n"); printReport(r) }
            exit(1)
        }
        print("\n  Self-check running: the fans spin up, then go back to macOS (≈ 15–25 s)…")
        let start = Date()
        while true {
            Thread.sleep(forTimeInterval: 1)
            guard let r = try DaemonClient.status().selfTest else { continue }
            if !r.running && r.started >= start.addingTimeInterval(-2) { print(""); printReport(r); exit(r.passed == true ? 0 : 1) }
            if Date().timeIntervalSince(start) > 90 { print("  timed out waiting for the result"); exit(1) }
        }
    }
    guard let r = st.selfTest else { print("\n  No self-check has run yet. Run `fanctl doctor` (needs an admin account)."); return }
    print("")
    printReport(r)
}

private func printReport(_ r: SelfTestReport) {
    let when = DateFormatter.localizedString(from: r.started, dateStyle: .short, timeStyle: .short)
    print("  Self-check \(when)\(r.automatic ? " (automatic, after a macOS update)" : "") on \(r.os)")
    for s in r.steps {
        print("    \(s.ok ? "✓" : "✗") " + s.name.padding(toLength: 22, withPad: " ", startingAt: 0) + s.detail)
    }
    switch r.passed {
    case true?: print("\n  Fan control works on this Mac.")
    case false?: print("\n  Fan control has a problem; see above. macOS keeps managing the fans meanwhile.")
    case nil: print("\n  (still running)")
    }
}

// MARK: - bench

/// `fanctl bench [--minutes N] [--profile ID]`: the same all-core load twice, once with macOS
/// managing the fans (Apple Auto) and once with a Thermal profile, from the same starting
/// temperature. Compares sustained throughput (falls when the chip throttles), temperatures,
/// fan speed and macOS thermal pressure.
func cmdBench(_ args: [String]) throws {
    func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
    let minutes = Double(value("--minutes") ?? "") ?? 3
    guard minutes >= 0.5 && minutes <= 30 else { fail("--minutes must be between 0.5 and 30") }
    let config = try loadConfig()
    let original = try DaemonClient.status().profileID
    let thermalProfile = value("--profile") ?? (original == BuiltIn.apple.id ? BuiltIn.balanced.id : original)
    guard let thermalName = config.profile(thermalProfile)?.name else { fail("unknown profile '\(thermalProfile)'") }
    let threads = ProcessInfo.processInfo.activeProcessorCount

    print("""
    Thermal bench: \(threads) threads of CPU load for \(formatSpan(minutes * 60)), twice:
      1. Apple Auto (macOS manages the fans)
      2. \(thermalName)
    Each run starts from the same temperature. Close heavy apps; keep the Mac on power. Ctrl-C restores your profile.

    """)
    benchRestoreProfile = original
    signal(SIGINT) { _ in
        csmc_stress_stop()
        if let p = benchRestoreProfile { _ = try? DaemonClient.perform(.setProfile(id: p)) }
        print("\ninterrupted; profile restored")
        exit(130)
    }
    defer { _ = try? DaemonClient.perform(.setProfile(id: original)); benchRestoreProfile = nil }

    // Start temperature: what the Mac idles at now, plus a little.
    let idle = try DaemonClient.status().hotspot ?? 50
    let startTemp = max(idle + 3, 50)
    var results: [BenchResult] = []
    for (i, id) in [BuiltIn.apple.id, thermalProfile].enumerated() {
        try DaemonClient.perform(.setProfile(id: id))
        let name = config.profile(id)?.name ?? id
        print("[\(i + 1)/2] \(name): cooling to \(Int(startTemp)) °C…", terminator: "")
        fflush(stdout)
        let coolStart = Date()
        while let t = try DaemonClient.status().hotspot, t > startTemp, Date().timeIntervalSince(coolStart) < 600 {
            Thread.sleep(forTimeInterval: 2)
        }
        print(" running")
        results.append(try runLoad(name: name, threads: threads, seconds: minutes * 60))
    }
    printBench(results)
}

nonisolated(unsafe) private var benchRestoreProfile: String?

struct BenchResult {
    var name: String
    var rounds: [Double] = []      // rounds per second, per 5 s window
    var hotspot: [Double] = []
    var rpm: [Double] = []
    var pressureSeconds = 0.0      // time at "serious" or worse
    var seconds = 0.0

    var average: Double { rounds.isEmpty ? 0 : rounds.reduce(0, +) / Double(rounds.count) }
    /// The last third: the sustained rate once heat has built up.
    var sustained: Double {
        let tail = rounds.suffix(max(1, rounds.count / 3))
        return tail.reduce(0, +) / Double(tail.count)
    }
}

private func runLoad(name: String, threads: Int, seconds: Double) throws -> BenchResult {
    var r = BenchResult(name: name)
    csmc_stress_start(Int32(threads))
    defer { csmc_stress_stop() }
    let start = Date()
    var lastRounds = csmc_stress_rounds(), lastTime = Date()
    while Date().timeIntervalSince(start) < seconds {
        Thread.sleep(forTimeInterval: 5)
        let now = Date(), rounds = csmc_stress_rounds()
        r.rounds.append(Double(rounds - lastRounds) / now.timeIntervalSince(lastTime))
        lastRounds = rounds
        lastTime = now
        let st = try DaemonClient.status()
        if let h = st.hotspot { r.hotspot.append(h) }
        r.rpm.append(st.fans.map(\.actualRPM).max() ?? 0)
        if ProcessInfo.processInfo.thermalState.rawValue >= 2 { r.pressureSeconds += 5 }
        let elapsed = now.timeIntervalSince(start)
        print(String(format: "\r  %3.0f%%  %.0f °C  %5.0f rpm  %6.1f rounds/s ", min(100, elapsed / seconds * 100),
                     r.hotspot.last ?? 0, r.rpm.last ?? 0, r.rounds.last ?? 0), terminator: "")
        fflush(stdout)
    }
    r.seconds = Date().timeIntervalSince(start)
    print("")
    return r
}

private func printBench(_ results: [BenchResult]) {
    guard results.count == 2 else { return }
    let (a, t) = (results[0], results[1])
    func avg(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }
    func row(_ label: String, _ x: String, _ y: String) {
        print("  " + label.padding(toLength: 28, withPad: " ", startingAt: 0) + x.padding(toLength: 16, withPad: " ", startingAt: 0) + y)
    }
    func pressure(_ s: Double) -> String { s < 1 ? "none" : s < 60 ? "\(Int(s)) s" : formatSpan(s) }
    print("\nResults\n")
    row("", a.name, t.name)
    row("Throughput, average", String(format: "%.1f /s", a.average), String(format: "%.1f /s", t.average))
    row("Throughput, sustained", String(format: "%.1f /s", a.sustained), String(format: "%.1f /s", t.sustained))
    row("Hotspot, average", String(format: "%.1f °C", avg(a.hotspot)), String(format: "%.1f °C", avg(t.hotspot)))
    row("Hotspot, peak", String(format: "%.1f °C", a.hotspot.max() ?? 0), String(format: "%.1f °C", t.hotspot.max() ?? 0))
    row("Fan speed, average", String(format: "%.0f rpm", avg(a.rpm)), String(format: "%.0f rpm", avg(t.rpm)))
    row("Thermal pressure ≥ serious", pressure(a.pressureSeconds), pressure(t.pressureSeconds))
    let gain = a.sustained > 0 ? (t.sustained / a.sustained - 1) * 100 : 0
    print(String(format: "\n  Sustained throughput with %@: %+.1f %% vs Apple Auto", t.name, gain))
    if abs(gain) < 2 {
        print("  (Within noise: this load didn't make the Mac throttle. Try --minutes 10.)")
    }
}

// MARK: - learn

/// `fanctl learn`: suggestions from learn mode; `add NAME [MODIFIER]`, `dismiss NAME`.
func cmdLearn(_ args: [String]) throws {
    var config = try loadConfig()
    switch args.first {
    case "add":
        guard args.count >= 2 else { fail("usage: fanctl learn add NAME [MODIFIER]") }
        let name = args[1].lowercased(), modifier = args.count > 2 ? args[2] : BuiltIn.build.id
        guard config.modifier(modifier) != nil else { fail("unknown modifier '\(modifier)'") }
        config.addLearnedWorkload(name, modifier: modifier)
        try DaemonClient.perform(.putConfig(config))
        print("added '\(name)': it now switches on \(config.modifier(modifier)?.name ?? modifier) when busy (rule learned-\(modifier))")
    case "dismiss":
        guard args.count >= 2 else { fail("usage: fanctl learn dismiss NAME") }
        config.dismissSuggestion(args[1].lowercased())
        try DaemonClient.perform(.putConfig(config))
        print("dismissed '\(args[1])'")
    case nil, "--json":
        let s = try DaemonClient.status().suggestions ?? []
        if args.contains("--json") { printJSON(s); return }
        guard !s.isEmpty else {
            print("No suggestions yet. Processes that no workload rule knows are suggested after about a minute at ≥ \(Int(WorkloadLearner.heavyCPU)) % CPU.")
            return
        }
        print("Busy processes no workload rule knows:\n")
        for x in s {
            let ago = Date().timeIntervalSinceReferenceDate - x.lastSeen
            print("  " + x.name.padding(toLength: 28, withPad: " ", startingAt: 0)
                + "busy \(formatDuration(x.heavySeconds)), peak \(Int(x.peakCPU)) % CPU, last seen \(formatDuration(ago)) ago")
        }
        print("\nAdd one:  fanctl learn add NAME [build|heavy]     Hide one:  fanctl learn dismiss NAME")
    default:
        fail("usage: fanctl learn [add NAME [MODIFIER] | dismiss NAME]")
    }
}
