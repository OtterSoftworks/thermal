// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import ThermalCore

@Suite struct WorkloadTests {
    /// A process tree sample: cargo with `n` rustc children each using `pct` % of a core.
    private func cargo(rustc n: Int, pct: Double, at t: Double, base: [Int32: UInt64] = [:]) -> [ProcessSample] {
        var s = [ProcessSample(pid: 100, ppid: 50, start: 1, cpuNanos: UInt64(t * 0.05 * 1e9), name: "cargo"),
                 ProcessSample(pid: 50, ppid: 1, start: 1, cpuNanos: 0, name: "zsh")]
        for i in 0..<n {
            s.append(ProcessSample(pid: Int32(200 + i), ppid: 100, start: 1, cpuNanos: UInt64(t * pct / 100 * 1e9), name: "rustc"))
        }
        return s
    }

    @Test func detectsBuildTreeAfterSustainAndReleasesAfterGap() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        for t in stride(from: 0.0, through: 4, by: 2) { d.update(cargo(rustc: 8, pct: 100, at: t), rules: rules, now: t) }
        #expect(d.matches["rust"]?.active == true)
        #expect(d.activeModifiers.contains("build"))
        #expect(d.matches["rust"]?.processes == "rustc ×8, cargo")
        #expect(abs((d.matches["rust"]?.cpuPercent ?? 0) - 805) < 1)
        #expect(d.matches["generic"] == nil) // claimed by the Rust rule, not double-counted
        // Build ends (processes gone): stays on for releaseSeconds, then off.
        d.update([], rules: rules, now: 6)
        #expect(d.activeModifiers.contains("build"))
        #expect(d.matches["rust"]?.processes == "rustc ×8, cargo (stopped)")
        d.update([], rules: rules, now: 17)
        #expect(!d.activeModifiers.contains("build"))
    }

    @Test func shortBlipDoesNotTrigger() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        d.update(cargo(rustc: 8, pct: 100, at: 0), rules: rules, now: 0)
        d.update(cargo(rustc: 8, pct: 100, at: 2), rules: rules, now: 2) // over threshold for 0 s so far
        d.update([], rules: rules, now: 4)
        #expect(!d.activeModifiers.contains("build"))
    }

    @Test func genericCatchesUnknownHeavyProcess() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        func zig(_ t: Double) -> [ProcessSample] { [ProcessSample(pid: 300, ppid: 1, start: 1, cpuNanos: UInt64(t * 6 * 1e9), name: "zig")] }
        for t in stride(from: 0.0, through: 24, by: 2) { d.update(zig(t), rules: rules, now: t) }
        #expect(d.matches["generic"]?.active == true)
        #expect(d.matches["generic"]?.processes == "zig")
        #expect(d.activeModifiers == ["heavy"])
    }

    @Test func genericSumsAProcessTree() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        // `make -j8` with an unlisted compiler: eight single-core children under one shell.
        func tree(_ t: Double) -> [ProcessSample] {
            [ProcessSample(pid: 10, ppid: 1, start: 1, cpuNanos: 0, name: "Terminal"),
             ProcessSample(pid: 11, ppid: 10, start: 1, cpuNanos: 0, name: "zsh")]
                + (0..<8).map { ProcessSample(pid: Int32(400 + $0), ppid: 11, start: 1, cpuNanos: UInt64(t * 1e9), name: "zigc") }
        }
        for t in stride(from: 0.0, through: 24, by: 2) { d.update(tree(t), rules: rules, now: t) }
        #expect(d.matches["generic"]?.active == true)
        #expect(d.matches["generic"]?.processes == "zigc ×8")
        // Separate one-core processes in different apps do not add up.
        var e = WorkloadDetector()
        func apart(_ t: Double) -> [ProcessSample] {
            (0..<8).map { ProcessSample(pid: Int32(500 + $0), ppid: 1, start: 1, cpuNanos: UInt64(t * 1e9), name: "app\($0)") }
        }
        for t in stride(from: 0.0, through: 24, by: 2) { e.update(apart(t), rules: rules, now: t) }
        #expect(e.matches["generic"]?.active != true)
    }

    @Test func longProcessNamesMatchDespiteKernelTruncation() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        // The kernel reports at most 32 characters.
        func vm(_ t: Double) -> [ProcessSample] {
            [ProcessSample(pid: 60, ppid: 1, start: 1, cpuNanos: UInt64(t * 3 * 1e9), name: "com.apple.Virtualization.Virtual")]
        }
        for t in stride(from: 0.0, through: 14, by: 2) { d.update(vm(t), rules: rules, now: t) }
        #expect(d.matches["vm"]?.active == true)
    }

    @Test func scanGateLearnsBackgroundLoad() {
        var g = ScanGate()
        var now = 0.0
        var open = false
        // Busy-ish idle Mac: 170 % background. After learning, it stays closed.
        for _ in 0..<60 { open = g.shouldScan(machineCPU: 170, lowestThreshold: 100, tracking: false, now: now); now += 2 }
        #expect(!open)
        // A build adds 800 %: opens at once.
        let opens = g.shouldScan(machineCPU: 970, lowestThreshold: 100, tracking: false, now: now)
        #expect(opens)
        // While tracking it stays open and does not learn the build as background.
        let before = g.baseline!
        for _ in 0..<300 { _ = g.shouldScan(machineCPU: 970, lowestThreshold: 100, tracking: true, now: now); now += 2 }
        #expect(g.baseline == before)
        // Unknown load (first call): scan.
        var fresh = ScanGate()
        let unknown = fresh.shouldScan(machineCPU: nil, lowestThreshold: 100, tracking: false, now: 0)
        #expect(unknown)
    }

    @Test func reusedPidIsNotACpuSpike() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        d.update([ProcessSample(pid: 7, ppid: 1, start: 1, cpuNanos: 500_000_000_000, name: "old")], rules: rules, now: 0)
        // Same pid, new process that started since: its own CPU only (0.1 s over 2 s = 5 %).
        d.update([ProcessSample(pid: 7, ppid: 1, start: 2, cpuNanos: 100_000_000, name: "new")], rules: rules, now: 2)
        #expect((d.matches["generic"]?.cpuPercent ?? 0) < 10)
    }

    @Test func migrationAddsHeavyModifier() {
        var cfg = ThermalConfig.default
        cfg.modifiers.removeAll { $0.id == "heavy" }
        cfg.version = 2
        let changed = cfg.migrate()
        #expect(changed && cfg.modifier("heavy") != nil && cfg.version == 3)
        #expect(cfg.effectiveWorkloads.count == BuiltIn.workloads.count)
    }
}

@Suite struct DetectionReviewTests {
    @Test func scanGateBackstopCatchesARiseFromAPlateau() {
        var g = ScanGate()
        var t = 0.0
        // 30 minutes at 190 % (below the 200 % VM threshold): the baseline absorbs it.
        var scans = 0
        while t < 1800 { if g.shouldScan(machineCPU: 190, lowestThreshold: 200, tracking: false, now: t) { scans += 1 }; t += 2 }
        // Then 250 %: within a minute the gate must open at least twice in a row.
        var opened = 0
        let end = t + 60
        while t < end { if g.shouldScan(machineCPU: 250, lowestThreshold: 200, tracking: false, now: t) { opened += 1 }; t += 2 }
        #expect(opened >= 2)
    }

    @Test func quietMachineStaysClosed() {
        var g = ScanGate()
        var opened = 0
        for i in 0..<600 where g.shouldScan(machineCPU: 60, lowestThreshold: 100, tracking: false, now: Double(i) * 2) { opened += 1 }
        #expect(opened <= 1) // only the very first call may open (no baseline yet)
    }

    @Test func shortLivedChildrenCountTowardsTheTree() {
        var d = WorkloadDetector()
        let rules = [WorkloadRule(id: "cpp", name: "C", processes: ["make"], minCPUPercent: 200, sustainSeconds: 0, modifier: "build")]
        let s = UInt64(1_000_000_000)
        d.update([ProcessSample(pid: 10, ppid: 1, start: 1, cpuNanos: 0, childNanos: 0, name: "make")], rules: rules, now: 0)
        // 2 s later make itself used little, but its exited compilers used 8 s of CPU (400 %).
        d.update([ProcessSample(pid: 10, ppid: 1, start: 1, cpuNanos: s / 10, childNanos: 8 * s, name: "make")], rules: rules, now: 2)
        #expect((d.matches["cpp"]?.cpuPercent ?? 0) >= 390)
    }

    @Test func interpreterArgumentsMatch() {
        let names: Set<String> = ["tsc", "gradle", "plexus-classworlds"]
        #expect(WorkloadDetector.matches(ProcessSample(pid: 1, ppid: 1, start: 0, cpuNanos: 0, name: "node", args: ["tsc"]), names))
        #expect(WorkloadDetector.matches(ProcessSample(pid: 1, ppid: 1, start: 0, cpuNanos: 0, name: "java", args: ["gradle-launcher-8.5.jar"]), names))
        #expect(WorkloadDetector.matches(ProcessSample(pid: 1, ppid: 1, start: 0, cpuNanos: 0, name: "java", args: ["plexus-classworlds-2.8.0.jar"]), names))
        #expect(!WorkloadDetector.matches(ProcessSample(pid: 1, ppid: 1, start: 0, cpuNanos: 0, name: "node", args: ["server.js"]), names))
    }
}

@Suite struct LearnTests {
    private func sample(_ pid: Int32, _ name: String, cpuSeconds: Double, args: [String] = []) -> ProcessSample {
        ProcessSample(pid: pid, ppid: 1, start: 1, cpuNanos: UInt64(cpuSeconds * 1e9), name: name, args: args)
    }

    @Test func suggestsAnUnknownBusyProcessAfterAMinute() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        var cpu = 0.0
        for t in stride(from: 0.0, through: 80, by: 2) {
            d.update([sample(50, "zig", cpuSeconds: cpu), sample(51, "cargo", cpuSeconds: cpu)], rules: rules, now: t)
            cpu += 2 * 4 // 400 % each
        }
        let names = d.learner.suggestions.map(\.name)
        #expect(names == ["zig"]) // cargo is known (Rust rule)
        #expect((d.learner.suggestions.first?.peakCPU ?? 0) >= 390)
    }

    @Test func interpretersAreNamedByTheirScriptAndSystemProcessesAreSkipped() {
        #expect(WorkloadLearner.learnName(sample(1, "node", cpuSeconds: 0, args: ["eleventy.js"])) == "eleventy")
        #expect(WorkloadLearner.learnName(sample(1, "zig", cpuSeconds: 0)) == "zig")
        // Arguments that aren't plain tool names are never used (they could hold secrets).
        #expect(WorkloadLearner.learnName(sample(1, "python3", cpuSeconds: 0, args: ["token=abc123"])) == "python3")
        #expect(WorkloadLearner.learnName(sample(1, "node", cpuSeconds: 0, args: ["{\"key\":1}"])) == "node")
        var l = WorkloadLearner()
        for t in stride(from: 0.0, through: 90, by: 2) {
            l.update(unclaimed: [(sample(1, "mds_stores", cpuSeconds: 0), 300), (sample(2, "com.apple.foo", cpuSeconds: 0), 300)],
                     known: [], now: t)
        }
        #expect(l.suggestions.isEmpty)
    }

    @Test func addingCreatesALearnedRuleAndHidesTheSuggestion() {
        var c = ThermalConfig.default
        let s = [WorkloadSuggestion(name: "zig", heavySeconds: 90, peakCPU: 600, lastSeen: 0),
                 WorkloadSuggestion(name: "blender-cli", heavySeconds: 70, peakCPU: 300, lastSeen: 0)]
        c.addLearnedWorkload("zig", modifier: "build")
        c.addLearnedWorkload("zig", modifier: "build") // no duplicate
        #expect(c.effectiveWorkloads.first { $0.id == "learned-build" }?.processes == ["zig"])
        c.dismissSuggestion("blender-cli")
        #expect(c.openSuggestions(s).isEmpty)
        #expect(BuiltIn.workloads.allSatisfy { r in c.effectiveWorkloads.contains { $0.id == r.id } }) // built-ins kept
    }
}

@Suite struct ProcessNameTests {
    @Test func controlAndFormatCharactersAreReplaced() {
        #expect(WorkloadDetector.displayName("cargo") == "cargo")
        #expect(WorkloadDetector.displayName("evil\nINFO fake line") == "evil?INFO fake line")
        #expect(WorkloadDetector.displayName("x\u{1B}[31mred") == "x?[31mred")
        #expect(WorkloadDetector.displayName("a\u{202E}b") == "a?b") // right-to-left override
        #expect(WorkloadDetector.displayName(String(repeating: "a", count: 100)).count == 64)
    }
}
