// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SMCKit
import ThermalCore

/// Prints the usage; exits 0 when asked for (help), 2 after a usage error.
func usage(_ code: Int32 = 2) -> Never {
    let text = """
    fanctl: control Thermal's fan daemon

      fanctl [status] [--json]          Fans, temperatures, active profile and why (--json: all sensors)
      fanctl help                       This text
      fanctl watch                      Live status, refreshed every second
      fanctl --version                  fanctl and daemon versions
      fanctl profiles [--json]          List profiles and modifiers
      fanctl profile ID                 Switch the base profile (apple, silent, balanced, performance, max)
      fanctl profile new NAME [--from ID]   Copy a profile (default: balanced) under a new name
      fanctl profile delete ID          Delete one of your own profiles
      fanctl curve ID [--json]          Show a profile's curve(s)
      fanctl curve ID set 60:0,70:25,85:65,95:100 [--fan N]   Replace a profile's curve points
      fanctl set FAN|all MODE           Pin fans: auto | 55% | 3000rpm | clear
      fanctl boost [DURATION|off]       Max fans for a while (default 10m), e.g. 90s, 15m, 1h
      fanctl mod ID on [DURATION] | off Switch a modifier (e.g. build), stacked on the profile
      fanctl workloads [--json]         Automatic workload detection: rules and what is detected now
      fanctl workload ID on|off         Enable or disable one detection rule
      fanctl rules [--json]             Automation rules, which conditions hold now, what matches
      fanctl rule ID on|off             Enable or disable one automation rule
      fanctl history [1h|6h|24h|DURATION] [--json]   Temperatures, fan use and events (default 1h)
      fanctl config get | set FILE      Read or replace the daemon's JSON config
      fanctl sensors [--all]            Sensor groups, read directly (no daemon); --all: every sensor
      fanctl fanmap [--seconds N]       Experiment: which sensors each fan cools (~5 min, loud)
      fanctl learn [add NAME [MODIFIER] | dismiss NAME]   Busy processes no workload knows (default modifier: build)
      fanctl doctor [--last]            Check that fan control works (spins the fans ~15 s); --last: last result
      fanctl bench [--minutes N] [--profile ID]   Same CPU load under Apple Auto and a profile; compare
      fanctl diag [COMMAND]             Low-level SMC diagnostics (keys, fans, test, auto; `fanctl diag` lists them)

    Shortcuts / launchers: open "thermal://boost?minutes=15", thermal://profile/silent, thermal://open/control
    Workflow example:  fanctl mod build on && cargo build --release; fanctl mod build off
    Durations: 90s, 15m, 1h (a bare number is minutes). Full reference: docs/fanctl.md
    """
    if code == 0 { print(text) } else { fputs(text + "\n", stderr) }
    exit(code)
}

func formatSpan(_ s: Double) -> String {
    s >= 3600 ? "\(Int(s) / 3600) h" + (Int(s) % 3600 >= 60 ? " \(Int(s) % 3600 / 60) min" : "")
        : "\(Int(s / 60)) min"
}

func loadConfig() throws -> ThermalConfig {
    try ThermalJSON.decoder().decode(ThermalConfig.self, from: DaemonClient.perform(.getConfig) ?? Data())
}

func printJSON<T: Encodable>(_ value: T) {
    guard let data = try? ThermalJSON.encoder(pretty: true).encode(value) else { fail("could not encode JSON") }
    print(String(decoding: data, as: UTF8.self))
}

func fail(_ error: Any) -> Never {
    fputs("fanctl: \(error)\n", stderr)
    exit(1)
}

func printStatus(_ st: ThermalStatus) {
    print("Profile: \(st.profileName)    \(st.reason)")
    if let c = st.conflicts, !c.isEmpty { print("⚠ Other fan tool active: \(c.joined(separator: ", ")) (they fight over the fans)") }
    for m in st.modifiers {
        print("  ⊕ \(m.name) — \(m.phaseText(temperature: { String(format: "%.0f °C", $0) }, duration: formatDuration))"
            + (m.because.map { " — \($0)" } ?? ""))
    }
    print("")
    for f in st.fans {
        let pct = f.maxRPM > f.minRPM ? max(0, (f.actualRPM - f.minRPM) / (f.maxRPM - f.minRPM) * 100) : 0
        let bar = String(repeating: "█", count: Int(pct / 5)) + String(repeating: "·", count: 20 - Int(pct / 5))
        let target = f.targetRPM.map { " → \(Int($0))" } ?? ""
        print("  " + f.name.padding(toLength: 6, withPad: " ", startingAt: 0) + String(format: "%5d RPM", Int(f.actualRPM)) + target.padding(toLength: 8, withPad: " ", startingAt: 0) + "  \(bar)  [\(f.control)] \(f.source)")
    }
    print("")
    let order = ["cpu.p", "cpu.e", "gpu", "soc", "die", "memory", "storage", "battery"]
    for g in order {
        guard let s = st.groups[g] else { continue }
        print("  " + (SensorCatalog.groupNames[g] ?? g).padding(toLength: 24, withPad: " ", startingAt: 0) + String(format: "max %5.1f °C   mean %5.1f °C   (%d sensors)", s.max, s.mean, s.count))
    }
    if let h = st.hotspot { print(String(format: "\n  Hotspot (curves & safety): %.1f °C", h)) }
}

var args = Array(CommandLine.arguments.dropFirst())
if args.first == "--json" { args.insert("status", at: 0) } // `fanctl --json` = `fanctl status --json`
let cmd = args.first ?? "status"
let rest = Array(args.dropFirst())
let json = rest.contains("--json")

do {
    switch cmd {
    case "status":
        let st = try DaemonClient.status(detail: rest.contains("--json"))
        if rest.contains("--json") {
            print(String(decoding: try ThermalJSON.encoder(pretty: true).encode(st), as: UTF8.self))
        } else {
            printStatus(st)
        }

    case "watch":
        while true {
            let st = try DaemonClient.status()
            print("\u{1B}[2J\u{1B}[H", terminator: "")
            printStatus(st)
            print("\n  (Ctrl-C to quit)")
            Thread.sleep(forTimeInterval: 1)
        }

    case "profiles":
        let config = try loadConfig()
        if json {
            struct Out: Encodable { let active: String; let profiles: [Profile]; let modifiers: [Modifier] }
            printJSON(Out(active: config.activeProfile, profiles: config.profiles, modifiers: config.modifiers))
            break
        }
        print("Profiles:")
        for p in config.profiles { print("  \(p.id == config.activeProfile ? "●" : " ") \(p.id.padding(toLength: 12, withPad: " ", startingAt: 0)) \(p.name)") }
        print("Modifiers (stack on top of the profile):")
        for m in config.modifiers {
            print("    \(m.id.padding(toLength: 12, withPad: " ", startingAt: 0)) \(m.name): \(m.effectSummary())")
        }

    case "profile":
        guard let id = rest.first else { usage() }
        switch id {
        case "new":
            guard rest.count >= 2 else { usage() }
            var config = try loadConfig()
            let fromID = rest.firstIndex(of: "--from").flatMap { rest.indices.contains($0 + 1) ? rest[$0 + 1] : nil } ?? "balanced"
            guard var p = config.profile(fromID) else { fail("unknown profile '\(fromID)'") }
            p.name = rest[1]
            p.id = Parse.profileID(fromName: rest[1])
            guard !p.id.isEmpty, config.profile(p.id) == nil else { fail("a profile with id '\(p.id)' exists") }
            config.profiles.append(p)
            try DaemonClient.perform(.putConfig(config))
            print("Created '\(p.name)' (id \(p.id)) from \(fromID). Edit: fanctl curve \(p.id) set …, switch: fanctl profile \(p.id)")
        case "delete":
            guard rest.count == 2 else { usage() }
            var config = try loadConfig()
            let target = rest[1]
            guard !BuiltIn.profiles.contains(where: { $0.id == target }) else { fail("built-in profiles can't be deleted") }
            guard target != config.activeProfile else { fail("'\(target)' is active; switch to another profile first") }
            guard config.profile(target) != nil else { fail("unknown profile '\(target)'") }
            config.profiles.removeAll { $0.id == target }
            try DaemonClient.perform(.putConfig(config))
            print("Deleted \(target)")
        default:
            try DaemonClient.perform(.setProfile(id: id))
            print("Profile → \(id)")
        }

    case "curve":
        guard let id = rest.first else { usage() }
        var config = try loadConfig()
        guard let pi = config.profiles.firstIndex(where: { $0.id == id }) else { fail("unknown profile '\(id)'") }
        var p = config.profiles[pi]
        var fan: Int?
        if let i = rest.firstIndex(of: "--fan") {
            guard rest.indices.contains(i + 1), let n = Int(rest[i + 1]), n >= 0 else { fail("--fan needs a fan number, e.g. --fan 0") }
            fan = n
        }
        if rest.count >= 3, rest[1] == "set" {
            guard !BuiltIn.profiles.contains(where: { $0.id == id }) else {
                fail("built-in profiles can't be edited; copy it first: fanctl profile new \"My \(p.name)\" --from \(id)")
            }
            let points = try Parse.curvePoints(rest[2])
            let fans = fan.map { [$0] } ?? Array(0..<max(1, p.fans.count))
            for i in fans {
                guard case .curve(var c) = p.mode(forFan: i) else { fail("fan \(i) of '\(id)' is not on a curve") }
                c.points = points
                if p.fans.count <= 1 { p.fans = [.curve(c)] } else if p.fans.indices.contains(i) { p.fans[i] = .curve(c) }
            }
            config.profiles[pi] = p
            try DaemonClient.perform(.putConfig(config))
            print("Curve of \(p.name) → " + points.map { "\(Int($0.celsius))°C \(Int($0.percent))%" }.joined(separator: ", "))
        } else {
            if json { printJSON(p.fans); break }
            let count = max(1, p.fans.count)
            for i in 0..<count where fan == nil || fan == i {
                let label = count == 1 ? "All fans" : "Fan \(i)"
                switch p.mode(forFan: i) {
                case .system: print("\(label): macOS")
                case .fixed(let pct): print("\(label): fixed \(Int(pct)) %")
                case .curve(let c):
                    print("\(label): curve on \(c.source.inputs.joined(separator: "+")) (\(c.source.aggregate.rawValue)), below the first point: \(c.below == .system ? "macOS" : "minimum")")
                    print("  " + c.points.map { "\(Int($0.celsius))°C → \(Int($0.percent))%" }.joined(separator: "   "))
                    print("  as text: " + c.points.map { "\(Int($0.celsius)):\(Int($0.percent))" }.joined(separator: ","))
                }
            }
        }

    case "set":
        guard rest.count == 2 else { usage() }
        let st = try DaemonClient.status()
        let fans: [FanStatus] = rest[0] == "all" ? st.fans : (Int(rest[0]).flatMap { i in st.fans.first { $0.index == i } }.map { [$0] } ?? [])
        guard !fans.isEmpty else { fail("no fan '\(rest[0])' (fans: \(st.fans.map { String($0.index) }.joined(separator: ", ")), or 'all')") }
        for f in fans {
            let mode = try Parse.fanPin(rest[1], minRPM: f.minRPM, maxRPM: f.maxRPM)
            try DaemonClient.perform(.setFanOverride(fan: f.index, mode: mode))
        }
        print("ok")

    case "boost":
        guard rest.count <= 1 else { usage() }
        if rest.first == "off" {
            try DaemonClient.perform(.boost(seconds: nil))
            print("Boost off")
        } else {
            let secs = try rest.first.map(Parse.duration) ?? 600
            try DaemonClient.perform(.boost(seconds: secs))
            print("Boost for \(formatDuration(secs))")
        }

    case "mod":
        guard (2...3).contains(rest.count) else { usage() }
        let on = try Parse.onOff(rest[1])
        guard on || rest.count == 2 else { fail("a duration only applies when switching on") }
        let secs = try rest.count > 2 ? Parse.duration(rest[2]) : nil
        try DaemonClient.perform(.setModifier(id: rest[0], on: on, seconds: secs))
        print("\(rest[0]) \(on ? "on" : "off (cooldown applies)")")

    case "workloads", "workload":
        let config = try loadConfig()
        if rest.count == 2 {
            let on = try Parse.onOff(rest[1])
            var rules = config.effectiveWorkloads
            guard let i = rules.firstIndex(where: { $0.id == rest[0] }) else { fail("unknown workload '\(rest[0])'") }
            rules[i].enabled = on
            var c = config
            c.workloads = rules
            try DaemonClient.perform(.putConfig(c))
            print("\(rules[i].name): detection \(on ? "on" : "off")")
        } else {
            guard rest.allSatisfy({ $0 == "--json" }) else { usage() }
            let liveList = try DaemonClient.status().workloads ?? []
            if json {
                struct Out: Encodable { let rules: [WorkloadRule]; let live: [WorkloadMatch] }
                printJSON(Out(rules: config.effectiveWorkloads, live: liveList))
                break
            }
            let live = Dictionary(liveList.map { ($0.ruleID, $0) }, uniquingKeysWith: { a, _ in a })
            print("Workload detection (switches modifiers while matching processes use ≥ the CPU shown):")
            for r in config.effectiveWorkloads {
                let state = !r.enabled ? "off   " : live[r.id]?.active == true ? "ACTIVE" : "on    "
                let what = r.isGeneric ? "any process" : r.processes.prefix(5).joined(separator: ", ") + (r.processes.count > 5 ? ", …" : "")
                print("  \(state) \(r.id.padding(toLength: 9, withPad: " ", startingAt: 0)) → \(r.modifier.padding(toLength: 6, withPad: " ", startingAt: 0)) ≥\(Int(r.minCPUPercent))% for \(Int(r.sustainSeconds))s  \(r.name) [\(what)]")
                if let m = live[r.id] { print("           now: \(m.summary)") }
            }
            print("\nToggle with: fanctl workload ID on|off")
        }

    case "rules", "rule":
        let config = try loadConfig()
        if rest.count == 2 {
            let on = try Parse.onOff(rest[1])
            var rules = config.effectiveRules
            guard let i = rules.firstIndex(where: { $0.id == rest[0] }) else { fail("unknown rule '\(rest[0])'") }
            rules[i].enabled = on
            var c = config
            c.rules = rules
            try DaemonClient.perform(.putConfig(c))
            print("\(rules[i].name): \(on ? "on" : "off")")
        } else {
            guard rest.allSatisfy({ $0 == "--json" }) else { usage() }
            let st = try DaemonClient.status(detail: true)
            if json {
                struct Out: Encodable { let rules: [AutomationRule]; let matching: [String]; let conditionHolds: [String: [Bool?]]; let profileRule: String? }
                printJSON(Out(rules: config.effectiveRules, matching: st.matchingRules ?? [], conditionHolds: st.conditionHolds ?? [:], profileRule: st.profileRule))
                break
            }
            let matching = Set(st.matchingRules ?? [])
            let holds = st.conditionHolds ?? [:]
            var unknown = false
            func name(_ a: RuleAction) -> String {
                switch a {
                case .profile(let id): return "profile " + (config.profile(id)?.name ?? id)
                case .modifier(let id): return "modifier " + (config.modifier(id)?.name ?? id)
                }
            }
            print("Automation rules (all conditions must hold; highest priority profile rule wins):")
            for r in config.effectiveRules.sorted(by: { $0.priority > $1.priority }) {
                let state = !r.enabled ? "off     " : matching.contains(r.id) ? "MATCHING" : "on      "
                print("  \(state) \(r.id.padding(toLength: 10, withPad: " ", startingAt: 0)) p\(r.priority)  \(r.name) → \(name(r.action))")
                for (i, c) in r.conditions.enumerated() {
                    let mark: String
                    let h = holds[r.id].flatMap { i < $0.count ? $0[i] : nil }
                    if h == nil { unknown = true }
                    switch h {
                    case true?: mark = "✓"
                    case false?: mark = "·"
                    case nil: mark = "?"
                    }
                    print("             \(mark) \(c.description)")
                }
            }
            if let p = st.profileRule { print("\nProfile set by rule: \(p)") }
            if unknown { print("\n? = needs the Thermal menu bar app running (it reports apps, calls and displays)") }
            print("\nToggle with: fanctl rule ID on|off")
        }

    case "history":
        let seconds = try rest.first { !$0.hasPrefix("-") }.map(Parse.duration) ?? 3600
        let h = try DaemonClient.history(seconds: seconds, maxPoints: 48)
        if json { printJSON(h); break }
        let s = h.summary
        func t(_ v: Double?) -> String { v.map { String(format: "%.0f °C", $0) } ?? "—" }
        print("Last \(formatSpan(seconds)) (\(formatSpan(s.seconds)) recorded):")
        print("  CPU average  mean \(t(s.cpuMean))   peak \(t(s.cpuMax))")
        print("  GPU average  mean \(t(s.gpuMean))")
        print("  Hottest sensor peak \(t(s.hotspotMax))")
        print("  Fans spinning \(Int((s.fansOnShare * 100).rounded())) % of the time, up to \(Int(s.rpmMax)) rpm")
        if !h.samples.isEmpty {
            let blocks = Array(" ▁▂▃▄▅▆▇█")
            func spark(_ vals: [Double?], lo: Double, hi: Double) -> String {
                String(vals.map { v in
                    guard let v else { return " " }
                    let f = max(0, min(1, (v - lo) / max(1, hi - lo)))
                    return blocks[Int((f * Double(blocks.count - 1)).rounded())]
                })
            }
            print("  CPU  " + spark(h.samples.map(\.cpu), lo: 35, hi: 95) + "  (35–95 °C)")
            // Scale to this Mac's fastest fan (fall back to the fastest speed recorded).
            let top = (try? DaemonClient.status().fans.map(\.maxRPM).max()).flatMap { $0 } ?? max(s.rpmMax, 1000)
            print("  Fans " + spark(h.samples.map { $0.rpm.max() }, lo: 0, hi: top) + "  (0–\(Int(top)) rpm)")
        }
        if !h.events.isEmpty {
            print("Events:")
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            for e in h.events.suffix(30) {
                print("  \(f.string(from: Date(timeIntervalSinceReferenceDate: e.time)))  \(e.text)")
            }
            if h.events.count > 30 { print("  (\(h.events.count - 30) earlier events: --json for all)") }
        }

    case "config":
        if rest.first == "get" {
            let data = try DaemonClient.perform(.getConfig) ?? Data()
            print(String(decoding: data, as: UTF8.self))
        } else if rest.first == "set", rest.count == 2 {
            let config = try ThermalJSON.decoder().decode(ThermalConfig.self, from: Data(contentsOf: URL(fileURLWithPath: rest[1])))
            try DaemonClient.perform(.putConfig(config))
            print("Config updated")
        } else { usage() }

    case "sensors":
        let smc = try SMC()
        var readings: [SensorReading] = []
        for key in try smc.allKeys() where key.hasPrefix("T") {
            guard (try? smc.keyInfo(key))?.type == "flt ", let v = try? smc.readDouble(key),
                  let d = SensorCatalog.describe(smcKey: key), SensorCatalog.isValid(v, group: d.group) else { continue }
            readings.append(SensorReading(id: "smc:\(key)", name: d.name, group: d.group, celsius: v))
        }
        var hid: [String: Double] = [:]
        for t in HIDThermal.read() where SensorCatalog.plausible.contains(t.celsius) { hid[t.name] = max(hid[t.name] ?? -999, t.celsius) }
        for (n, v) in hid { if let d = SensorCatalog.describe(hidName: n), SensorCatalog.isValid(v, group: d.group) { readings.append(SensorReading(id: "hid:\(n)", name: d.name, group: d.group, celsius: v)) } }
        let snap = SensorSnapshot(readings)
        for (g, s) in snap.groupStats.sorted(by: { $0.key < $1.key }) {
            print("group:\(g)".padding(toLength: 16, withPad: " ", startingAt: 0) + String(format: "n=%3d  min %5.1f  mean %5.1f  max %5.1f", s.count, s.min, s.mean, s.max))
        }
        if rest.contains("--all") {
            print("")
            for r in readings.sorted(by: { ($0.group, $0.id) < ($1.group, $1.id) }) {
                print("  " + r.id.padding(toLength: 24, withPad: " ", startingAt: 0) + r.name.padding(toLength: 28, withPad: " ", startingAt: 0) + String(format: "%5.1f °C", r.celsius))
            }
        }
        print(String(format: "\nhotspot (default curve source): %.1f °C", snap.value(.hotspot) ?? .nan))

    case "fanmap":
        cmdFanMap(rest)
    case "learn":
        try cmdLearn(rest)

    case "doctor":
        try cmdDoctor(rest)

    case "bench":
        try cmdBench(rest)

    case "diag":
        runDiag(rest)

    case "--version", "version":
        print("fanctl \(ThermalVersion.current)")
        if let st = try? DaemonClient.status() {
            print("daemon \(st.daemonVersion ?? "older than 0.3")")
            if let note = ThermalVersion.mismatch(daemon: st.daemonVersion) { print(note) }
        } else {
            print("daemon not reachable")
        }

    case "-h", "--help", "help":
        usage(0)

    default:
        usage()
    }
} catch {
    fail(error)
}
