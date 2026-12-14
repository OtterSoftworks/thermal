// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import ThermalCore

// `fanctl fanmap`: measures which sensors each fan cools.
//
// The SMC has no sensor→fan mapping, so this is an experiment: under a steady all-core load,
// alternate "left fast / right slow" (A) and "right fast / left slow" (B), A-B-A-B so slow
// drift cancels, and compare each sensor's settled temperature. A sensor that is cooler in A
// sits on the left fan's side; cooler in B, the right; no difference, shared.

// Single-threaded CLI: filled before the Ctrl-C handler is installed, only read afterwards.
nonisolated(unsafe) private var loadProcesses: [Process] = []

private func stopEverything() {
    for p in loadProcesses where p.isRunning { p.terminate() }
    _ = try? DaemonClient.perform(.clearOverrides)
}

private func startLoad() {
    let devNull = FileHandle(forWritingAtPath: "/dev/null")
    for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
        p.standardOutput = devNull
        try? p.run()
        loadProcesses.append(p)
    }
}

/// Raw readings only (held values of gated sensors would hide the effect).
private func sample() -> [String: (name: String, group: String, celsius: Double)] {
    guard let st = try? DaemonClient.status(detail: true) else { return [:] }
    var out: [String: (String, String, Double)] = [:]
    for r in st.sensors where r.heldSeconds == nil && !SensorHold.isPlaceholder(r) {
        out[r.id] = (r.name, r.group, r.celsius)
    }
    return out
}

private func setFans(left: Double, right: Double) throws {
    try DaemonClient.perform(.setFanOverride(fan: 0, mode: .fixed(percent: left)))
    try DaemonClient.perform(.setFanOverride(fan: 1, mode: .fixed(percent: right)))
}

func cmdFanMap(_ args: [String]) {
    var phaseSeconds = 60.0
    if let i = args.firstIndex(of: "--seconds"), i + 1 < args.count, let s = Double(args[i + 1]) { phaseSeconds = max(30, s) }
    let warmup = 75.0
    let total = Int(warmup + phaseSeconds * 4)

    print("""
    Fan map: which sensors does each fan cool?
      Runs all \(ProcessInfo.processInfo.activeProcessorCount) cores at 100 % (steady heat) and alternates the fans:
      A = left 100 % / right minimum, B = right 100 % / left minimum, as A-B-A-B.
      Takes about \(total / 60) min \(total % 60) s and is LOUD. Ctrl-C stops and restores everything.

    """)

    signal(SIGINT) { _ in
        print("\nStopping: ending load and handing fans back…")
        stopEverything()
        exit(130)
    }

    do {
        startLoad()
        try setFans(left: 60, right: 60)
        print("Warm-up \(Int(warmup)) s (both fans 60 %, waiting for steady state)…")
        Thread.sleep(forTimeInterval: warmup)

        // Per sensor: sums for A and B over the second half of each phase.
        var sums: [String: (a: Double, na: Int, b: Double, nb: Int)] = [:]
        var meta: [String: (name: String, group: String)] = [:]

        for (n, phase) in ["A", "B", "A", "B"].enumerated() {
            let leftFast = phase == "A"
            try setFans(left: leftFast ? 100 : 0, right: leftFast ? 0 : 100)
            print("Phase \(n + 1)/4 (\(phase): \(leftFast ? "left" : "right") fan fast)…", terminator: "")
            fflush(stdout)
            let start = Date()
            while Date().timeIntervalSince(start) < phaseSeconds {
                let elapsed = Date().timeIntervalSince(start)
                if elapsed >= phaseSeconds / 2 {
                    for (id, r) in sample() {
                        meta[id] = (r.name, r.group)
                        var s = sums[id] ?? (0, 0, 0, 0)
                        if leftFast { s.a += r.celsius; s.na += 1 } else { s.b += r.celsius; s.nb += 1 }
                        sums[id] = s
                    }
                }
                Thread.sleep(forTimeInterval: 2.5)
            }
            let st = try? DaemonClient.status()
            print(" fans " + (st?.fans.map { "\($0.name) \(Int($0.actualRPM))" }.joined(separator: ", ") ?? "?"))
        }
        stopEverything()

        // delta > 0: hotter when the left fan was slow → this sensor is cooled by the left fan.
        var rows: [(id: String, name: String, group: String, delta: Double)] = []
        for (id, s) in sums where s.na > 2 && s.nb > 2 {
            guard let m = meta[id] else { continue }
            rows.append((id, m.name, m.group, s.b / Double(s.nb) - s.a / Double(s.na)))
        }
        report(rows)
    } catch {
        stopEverything()
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

private func report(_ rows: [(id: String, name: String, group: String, delta: Double)]) {
    let threshold = 0.5
    print("\nPer category (average difference; + = cooled more by LEFT fan, − = by RIGHT fan):")
    let byGroup = Dictionary(grouping: rows, by: \.group)
    for (g, rs) in byGroup.sorted(by: { $0.key < $1.key }) {
        let mean = rs.map(\.delta).reduce(0, +) / Double(rs.count)
        let side = abs(mean) < threshold ? "shared" : mean > 0 ? "LEFT" : "RIGHT"
        let name = (SensorCatalog.groupNames[g] ?? g).padding(toLength: 26, withPad: " ", startingAt: 0)
        print("  \(name) \(String(format: "%+5.1f °C", mean))  \(side)  (\(rs.count) sensors)")
    }
    let sorted = rows.sorted { $0.delta > $1.delta }
    print("\nMost cooled by the LEFT fan:")
    for r in sorted.prefix(6) where r.delta >= threshold {
        print("  \(String(format: "%+5.1f °C", r.delta))  \(r.name) (\(r.id))")
    }
    print("\nMost cooled by the RIGHT fan:")
    for r in sorted.reversed().prefix(6) where r.delta <= -threshold {
        print("  \(String(format: "%+5.1f °C", r.delta))  \(r.name) (\(r.id))")
    }
    let shared = rows.filter { abs($0.delta) < threshold }.count
    print("\n\(shared) of \(rows.count) sensors differ by less than \(threshold) °C between the two (shared).")
}
