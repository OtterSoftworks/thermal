// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

// MARK: - Rules

/// Detects a kind of work from running processes and switches a modifier while it runs.
///
/// A rule matches processes by name **and everything they start**, so `cargo` with twelve
/// `rustc` children counts as one workload. CPU is summed over the whole matched tree.
public struct WorkloadRule: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    /// Process names (case-insensitive, exact). Empty: generic, "any process tree": CPU is summed
    /// per top-level tree (everything under one app or shell session), so `make -j` running
    /// eight single-core compilers counts as 800 %.
    public var processes: [String]
    /// Total CPU of the matched processes, in % of one core (800 = eight cores busy).
    public var minCPUPercent: Double
    /// The condition must hold this long before the modifier switches on (ignores blips).
    public var sustainSeconds: Double
    /// …and be false this long before it switches off (bridges gaps between build steps).
    /// After that, the modifier's own cooldown applies.
    public var releaseSeconds: Double
    /// Modifier to switch on, e.g. "build".
    public var modifier: String

    public init(id: String, name: String, enabled: Bool = true, processes: [String], minCPUPercent: Double,
                sustainSeconds: Double = 2, releaseSeconds: Double = 10, modifier: String) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.processes = processes
        self.minCPUPercent = minCPUPercent
        self.sustainSeconds = sustainSeconds
        self.releaseSeconds = releaseSeconds
        self.modifier = modifier
    }

    public var isGeneric: Bool { processes.isEmpty }
}

// MARK: - Samples and results

public struct ProcessSample: Sendable {
    public var pid: Int32
    public var ppid: Int32
    /// Start time; distinguishes a reused pid.
    public var start: UInt64
    /// Accumulated CPU time in nanoseconds.
    public var cpuNanos: UInt64
    /// CPU time of its exited children (the kernel adds a child's time when it is reaped).
    public var childNanos: UInt64
    public var name: String
    /// Interpreters only (node, java, python, shells): basenames of the non-flag arguments,
    /// lowercased, so `node …/tsc` can match "tsc". Empty for everything else.
    public var args: [String]

    public init(pid: Int32, ppid: Int32, start: UInt64, cpuNanos: UInt64, childNanos: UInt64 = 0,
                name: String, args: [String] = []) {
        self.pid = pid
        self.ppid = ppid
        self.start = start
        self.cpuNanos = cpuNanos
        self.childNanos = childNanos
        self.name = name
        self.args = args
    }
}

/// What a rule currently sees (also while below its threshold, for the UI).
public struct WorkloadMatch: Codable, Hashable, Sendable {
    public var ruleID: String
    public var modifier: String
    /// Total CPU in % of one core.
    public var cpuPercent: Double
    public var processCount: Int
    /// E.g. "rustc ×10, cargo".
    public var processes: String
    /// Switched on (sustained above threshold, or within its release time).
    public var active: Bool

    /// E.g. "cargo · rustc ×10 · 870 % CPU".
    public var summary: String { "\(processes) · \(Int(cpuPercent.rounded())) % CPU" }
}

// MARK: - Detector

/// Turns periodic process samples into active workloads. Pure: the daemon feeds it samples
/// from `csmc_processes`, tests feed it synthetic ones.
public struct WorkloadDetector: Sendable {
    private struct Prev: Sendable { var start: UInt64; var cpu: UInt64; var child: UInt64; var ppid: Int32 }
    private struct RuleState: Sendable {
        var trueSince: Double?
        var falseSince: Double?
        var active = false
        /// What it last matched while above its threshold: shown during the release time.
        var lastOver: WorkloadMatch?
    }

    private var previous: [Int32: Prev] = [:]
    private var previousTime: Double?
    private var states: [String: RuleState] = [:]

    /// Current view per enabled rule that matched anything (active or not).
    public private(set) var matches: [String: WorkloadMatch] = [:]

    public init() {}

    /// True while any rule is on or waiting out its sustain time: scanning must continue.
    public var isTracking: Bool { states.values.contains { $0.active || $0.trueSince != nil } }

    /// Forget the CPU baseline (after scans were skipped, a delta over the long gap would be
    /// misleading). The next update only records a new baseline.
    public mutating func resetBaseline() {
        previous = [:]
        previousTime = nil
    }

    /// Lowest CPU threshold of the enabled rules: below this machine-wide, nothing can fire.
    public static func lowestThreshold(_ rules: [WorkloadRule]) -> Double {
        rules.filter(\.enabled).map(\.minCPUPercent).min() ?? .infinity
    }

    /// A process name as shown in logs, status and terminals: any local user picks their
    /// processes' names, so control and formatting characters (newlines, escape sequences,
    /// bidi overrides) are replaced and the length is capped.
    public static func displayName(_ name: String) -> String {
        let cleaned = String(String.UnicodeScalarView(name.unicodeScalars.map { s in
            switch s.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return "?"
            default: return s
            }
        }))
        return cleaned.count > 64 ? String(cleaned.prefix(63)) + "…" : cleaned
    }

    /// The kernel keeps 32 characters of a process name (2 × MAXCOMLEN); compare on that.
    static func key(_ name: String) -> String { String(name.lowercased().prefix(32)) }

    /// By name, or for interpreters by an argument: exactly ("tsc", "mlx_lm.server") or as the
    /// start of a versioned file name ("gradle-launcher-8.5.jar" for "gradle").
    static func matches(_ s: ProcessSample, _ names: Set<String>) -> Bool {
        if names.contains(key(s.name)) { return true }
        for a in s.args {
            if names.contains(a) { return true }
            for n in names where n.count >= 3 && (a.hasPrefix(n + "-") || a.hasPrefix(n + ".")) { return true }
        }
        return false
    }

    /// Learn mode: busy processes no rule knows.
    public var learner = WorkloadLearner()

    /// Modifier IDs that detected workloads want on right now.
    public var activeModifiers: Set<String> { Set(matches.values.filter(\.active).map(\.modifier)) }

    /// Processes this detector never counts (itself, the window server, the kernel helpers…).
    public static let ignored: Set<String> = ["kernel_task", "launchd", "WindowServer", "nl.ottersoftware.thermal.daemon", "thermald"]

    public mutating func update(_ samples: [ProcessSample], rules: [WorkloadRule], now: Double) {
        let cpu = cpuPercent(samples, now: now)
        let byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let named = matchNamed(rules, cpu: cpu, byPID: byPID)
        var result = named.matches
        matchGeneric(rules, cpu: cpu, byPID: byPID, claimed: named.claimed, now: now, into: &result)
        matches = debounce(rules, result, now: now)
        // Forget rules that were removed or disabled.
        states = states.filter { id, _ in rules.contains { $0.id == id && $0.enabled } }
    }

    /// Per-process CPU % since the last sample (empty on the first scan).
    private mutating func cpuPercent(_ samples: [ProcessSample], now: Double) -> [Int32: Double] {
        let dt = previousTime.map { now - $0 } ?? 0
        let firstScan = previousTime == nil
        previousTime = now

        // Per-process CPU % since the last sample, including children that started and exited
        // in between (e.g. `make -j8` running 0.3 s compilers): their time shows up in the
        // parent's child time. Children seen alive last scan were already counted up to then,
        // so that part is subtracted when they disappear.
        var cpu: [Int32: Double] = [:]
        var next: [Int32: Prev] = [:]
        next.reserveCapacity(samples.count)
        let alive = Set(samples.map(\.pid))
        var alreadyCounted: [Int32: UInt64] = [:] // parent pid → CPU of its vanished children counted before
        if !firstScan {
            for (pid, p) in previous where !alive.contains(pid) { alreadyCounted[p.ppid, default: 0] &+= p.cpu }
        }
        for s in samples {
            next[s.pid] = Prev(start: s.start, cpu: s.cpuNanos, child: s.childNanos, ppid: s.ppid)
            guard dt > 0, !firstScan else { continue }
            var delta: UInt64
            if let p = previous[s.pid], p.start == s.start {
                delta = s.cpuNanos &- p.cpu
                if s.childNanos > p.child {
                    let reaped = s.childNanos - p.child
                    let counted = alreadyCounted[s.pid] ?? 0
                    if reaped > counted { delta &+= reaped - counted }
                }
            } else {
                delta = s.cpuNanos // started since the last scan: all its CPU is new
            }
            let pct = Double(delta) / 1e9 / dt * 100
            if pct > 0.5 { cpu[s.pid] = pct }
        }
        previous = next
        return cpu
    }

    /// Named rules: processes whose name (or an ancestor's) matches. Returns the matches and
    /// the processes they claimed, which generic rules then skip.
    private func matchNamed(_ rules: [WorkloadRule], cpu: [Int32: Double],
                            byPID: [Int32: ProcessSample]) -> (matches: [String: WorkloadMatch], claimed: Set<Int32>) {
        let named = rules.filter { $0.enabled && !$0.isGeneric }
        var claimed = Set<Int32>() // processes matched by a named rule (generic rules skip them)
        var result: [String: WorkloadMatch] = [:]

        for rule in named {
            let names = Set(rule.processes.map(Self.key))
            var memo: [Int32: Bool] = [:]
            func inTree(_ pid: Int32, depth: Int = 0) -> Bool {
                if let m = memo[pid] { return m }
                guard let s = byPID[pid], depth < 32 else { return false }
                let hit = Self.matches(s, names) || (s.ppid > 1 && s.ppid != pid && inTree(s.ppid, depth: depth + 1))
                memo[pid] = hit
                return hit
            }
            let pids = cpu.keys.filter { pid in
                guard let s = byPID[pid], !Self.ignored.contains(s.name) else { return false }
                return inTree(pid)
            }
            claimed.formUnion(pids)
            result[rule.id] = match(rule, pids: pids, cpu: cpu, byPID: byPID)
        }
        return (result, claimed)
    }

    /// Generic rules: the busiest top-level process tree. Also feeds learn mode.
    private mutating func matchGeneric(_ rules: [WorkloadRule], cpu: [Int32: Double], byPID: [Int32: ProcessSample],
                                       claimed: Set<Int32>, now: Double, into result: inout [String: WorkloadMatch]) {
        // Generic: the busiest top-level process tree (its root sits directly under launchd),
        // counting only processes no named rule claimed.
        var rootMemo: [Int32: Int32] = [:]
        func root(_ pid: Int32, depth: Int = 0) -> Int32 {
            if let r = rootMemo[pid] { return r }
            guard let s = byPID[pid], s.ppid > 1, s.ppid != pid, byPID[s.ppid] != nil, depth < 64 else { return pid }
            let r = root(s.ppid, depth: depth + 1)
            rootMemo[pid] = r
            return r
        }
        var trees: [Int32: [Int32]] = [:]
        for pid in cpu.keys where !claimed.contains(pid) {
            guard let s = byPID[pid], !Self.ignored.contains(s.name) else { continue }
            trees[root(pid), default: []].append(pid)
        }
        learner.update(unclaimed: cpu.compactMap { pid, pct in
            guard !claimed.contains(pid), let s = byPID[pid], !Self.ignored.contains(s.name) else { return nil }
            return (s, pct)
        }, known: Set(rules.flatMap { $0.processes.map(Self.key) }), now: now)
        let busiest = trees.max { a, b in
            a.value.reduce(0) { $0 + (cpu[$1] ?? 0) } < b.value.reduce(0) { $0 + (cpu[$1] ?? 0) }
        }
        for rule in rules where rule.enabled && rule.isGeneric {
            if let busiest { result[rule.id] = match(rule, pids: busiest.value, cpu: cpu, byPID: byPID) }
        }
    }

    /// Debounce into active/inactive (sustain and release times per rule).
    private mutating func debounce(_ rules: [WorkloadRule], _ result: [String: WorkloadMatch],
                                   now: Double) -> [String: WorkloadMatch] {
        // Debounce into active/inactive.
        var updated: [String: WorkloadMatch] = [:]
        for rule in rules where rule.enabled {
            var st = states[rule.id] ?? RuleState()
            var m = result[rule.id]
            let over = (m?.cpuPercent ?? 0) >= rule.minCPUPercent
            if over {
                st.lastOver = m
                st.falseSince = nil
                let since = st.trueSince ?? now
                st.trueSince = since
                if now - since >= rule.sustainSeconds { st.active = true }
            } else {
                st.trueSince = nil
                if st.active {
                    let since = st.falseSince ?? now
                    st.falseSince = since
                    if now - since >= rule.releaseSeconds { st.active = false; st.falseSince = nil }
                }
            }
            states[rule.id] = st
            if st.active && !over {
                // Within the release time: keep naming what triggered it (not whatever else
                // happens to be busiest now), marked as stopped, with its current CPU.
                let base = st.lastOver ?? m
                m = WorkloadMatch(ruleID: rule.id, modifier: rule.modifier, cpuPercent: m?.cpuPercent ?? 0,
                                  processCount: base?.processCount ?? 0,
                                  processes: (base?.processes ?? "workload") + " (stopped)", active: true)
            }
            if !st.active && !over { st.lastOver = nil }
            if var m {
                m.active = st.active
                updated[rule.id] = m
            }
        }
        return updated
    }

    private func match(_ rule: WorkloadRule, pids: [Int32], cpu: [Int32: Double],
                       byPID: [Int32: ProcessSample]) -> WorkloadMatch? {
        guard !pids.isEmpty else { return nil }
        var perName: [String: (count: Int, cpu: Double)] = [:]
        var total = 0.0
        for pid in pids {
            let c = cpu[pid] ?? 0
            total += c
            let name = Self.displayName(byPID[pid]?.name ?? "?")
            perName[name, default: (0, 0)].count += 1
            perName[name, default: (0, 0)].cpu += c
        }
        let top = perName.sorted { $0.value.cpu > $1.value.cpu }.prefix(2)
            .map { $0.value.count > 1 ? "\($0.key) ×\($0.value.count)" : $0.key }
        return WorkloadMatch(ruleID: rule.id, modifier: rule.modifier, cpuPercent: total, processCount: pids.count,
                             processes: top.joined(separator: ", "), active: false)
    }
}

// MARK: - Built-in library

extension BuiltIn {
    /// Heavier, longer work (VMs, media, local AI, anything maxing several cores).
    public static let heavy = Modifier(id: "heavy", name: "Heavy work", minPercent: 20, curveOffset: 5,
                                       cooldown: Cooldown(untilBelowCelsius: 60, minSeconds: 15, maxSeconds: 90))

    public static let workloads: [WorkloadRule] = [
        WorkloadRule(id: "rust", name: "Rust builds", processes: ["cargo", "rustc", "build-script-build"],
                     minCPUPercent: 150, modifier: "build"),
        WorkloadRule(id: "swift", name: "Swift / Xcode builds",
                     processes: ["swift-build", "swift-frontend", "swift-driver", "xcodebuild", "XCBBuildService", "swift-test"],
                     minCPUPercent: 150, modifier: "build"),
        WorkloadRule(id: "cpp", name: "C / C++ builds", processes: ["make", "gmake", "ninja", "cmake", "clang", "clang++", "cc1", "cc1plus", "ld", "ld64"],
                     minCPUPercent: 200, modifier: "build"),
        WorkloadRule(id: "go-java", name: "Go / Java builds", processes: ["go", "compile", "gradle", "gradlew", "mvn", "javac", "plexus-classworlds", "kotlin-compiler-embeddable"],
                     minCPUPercent: 200, sustainSeconds: 5, modifier: "build"),
        WorkloadRule(id: "js", name: "JS / TS builds", processes: ["tsc", "esbuild", "webpack", "vite", "next", "turbo", "bun", "deno"],
                     minCPUPercent: 200, sustainSeconds: 8, modifier: "build"),
        WorkloadRule(id: "vm", name: "Containers & VMs",
                     processes: ["com.apple.Virtualization.VirtualMachine", "qemu-system-aarch64", "qemu-system-x86_64", "vfkit", "krunkit", "OrbStack Helper"],
                     minCPUPercent: 200, sustainSeconds: 10, releaseSeconds: 20, modifier: "heavy"),
        WorkloadRule(id: "media", name: "Video & 3D", processes: ["ffmpeg", "HandBrakeCLI", "HandBrake", "Blender", "blender", "Compressor"],
                     minCPUPercent: 200, sustainSeconds: 5, releaseSeconds: 20, modifier: "heavy"),
        WorkloadRule(id: "ai", name: "Local AI", processes: ["ollama", "llama-server", "llama-cli", "mlx_lm.server", "LM Studio"],
                     minCPUPercent: 100, sustainSeconds: 5, releaseSeconds: 20, modifier: "heavy"),
        WorkloadRule(id: "generic", name: "Anything working hard (per app / terminal session)", processes: [],
                     minCPUPercent: 400, sustainSeconds: 20, releaseSeconds: 15, modifier: "heavy"),
    ]
}

// MARK: - Scan gate

/// Decides whether a process scan is worth doing, from machine-wide CPU (one cheap call).
///
/// A Mac with apps open idles at well over 100 % of one core (measured: ~170 % on the M4 Pro,
/// 12 % of 14 cores), so a fixed threshold would always open. Instead it learns the background
/// level — following drops within ~30 s, rises only over ~10 min so a long build doesn't become
/// "normal" — and opens when the load is clearly above it: a workload adds its CPU on top.
public struct ScanGate: Sendable {
    public private(set) var baseline: Double?
    private var lastTime: Double?
    /// Fraction of the lowest rule threshold the load must rise above the baseline.
    public var margin = 0.7

    public init() {}

    /// - Parameters:
    ///   - machineCPU: whole-machine CPU in % of one core, nil if unknown (then: scan).
    ///   - tracking: a rule is active or pending; scanning must continue regardless.
    /// Backstop: the baseline absorbs a load that stays below the threshold for ~10 minutes, so
    /// a later small step up would never open the gate. While the machine as a whole is busy
    /// enough for a rule to fire, scan anyway every `backstopInterval` (two ticks: the first
    /// only records a CPU baseline).
    public var backstopInterval = 60.0
    private var lastBackstop = -Double.infinity
    private var backstopTicksLeft = 0

    public mutating func shouldScan(machineCPU: Double?, lowestThreshold: Double, tracking: Bool, now: Double) -> Bool {
        defer { lastTime = now }
        guard let m = machineCPU else { return true }
        var open = tracking || m >= (baseline ?? 0) + lowestThreshold * margin
        if !open && backstopTicksLeft > 0 {
            backstopTicksLeft -= 1
            open = true
        } else if !open && m >= lowestThreshold && now - lastBackstop >= backstopInterval {
            lastBackstop = now
            backstopTicksLeft = 1
            open = true
        }
        if !tracking {
            if let b = baseline, let t = lastTime {
                let tau = m < b ? 30.0 : 600.0
                baseline = b + (1 - exp(-max(0, now - t) / tau)) * (m - b)
            } else {
                baseline = m
            }
        }
        return open
    }
}
