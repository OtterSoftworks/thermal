import Foundation
import SMCKit
import ThermalCore

func usage() -> Never {
    print("""
    fanctl: control Thermal's fan daemon

      fanctl [status] [--json]          Fans, temperatures, active profile and why (--json: all sensors)
      fanctl watch                      Live status, refreshed every second
      fanctl profiles                   List profiles and modifiers
      fanctl profile ID                 Switch the base profile (apple, silent, balanced, performance, max)
      fanctl set FAN|all MODE           Pin fans: auto | 55% | 3000rpm | clear
      fanctl boost [DURATION|off]       Max fans for a while (default 10m), e.g. 90s, 15m, 1h
      fanctl mod ID on [DURATION] | off Switch a modifier (e.g. build), stacked on the profile
      fanctl workloads                  Automatic workload detection: rules and what is detected now
      fanctl workload ID on|off         Enable or disable one detection rule
      fanctl rules                      Automation rules, which conditions hold now, what matches
      fanctl rule ID on|off             Enable or disable one automation rule
      fanctl config get | set FILE      Read or replace the daemon's JSON config
      fanctl sensors                    Named sensors and group summary (direct, no daemon)
      fanctl fanmap [--seconds N]       Experiment: which sensors each fan cools (~5 min, loud)
      fanctl diag …                     Low-level SMC diagnostics (see `fanctl diag`)

    Workflow example:  fanctl mod build on && cargo build --release; fanctl mod build off
    """)
    exit(2)
}

func fail(_ error: Any) -> Never {
    fputs("fanctl: \(error)\n", stderr)
    exit(1)
}

func parseDuration(_ s: String) -> Double? {
    let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600]
    if let unit = s.last, let mult = units[unit], let n = Double(s.dropLast()) { return n * mult }
    return Double(s).map { $0 * 60 } // bare number = minutes
}

func formatDuration(_ s: Double) -> String {
    s >= 3600 ? String(format: "%dh%02dm", Int(s) / 3600, Int(s) % 3600 / 60)
        : s >= 60 ? String(format: "%dm%02ds", Int(s) / 60, Int(s) % 60) : "\(Int(s))s"
}

func printStatus(_ st: ThermalStatus) {
    print("Profile: \(st.profileName)    \(st.reason)")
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

let args = Array(CommandLine.arguments.dropFirst())
let cmd = args.first ?? "status"
let rest = Array(args.dropFirst())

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
        let data = try DaemonClient.perform(.getConfig) ?? Data()
        let config = try ThermalJSON.decoder().decode(ThermalConfig.self, from: data)
        print("Profiles:")
        for p in config.profiles { print("  \(p.id == config.activeProfile ? "●" : " ") \(p.id.padding(toLength: 12, withPad: " ", startingAt: 0)) \(p.name)") }
        print("Modifiers (stack on top of the profile):")
        for m in config.modifiers {
            var parts: [String] = []
            if m.minPercent > 0 { parts.append("min \(Int(m.minPercent))%") }
            if m.addPercent > 0 { parts.append("+\(Int(m.addPercent))%") }
            if m.curveOffset > 0 { parts.append("ramp \(Int(m.curveOffset)) °C earlier") }
            if let cap = m.maxPercent { parts.append("cap \(Int(cap))%") }
            print("    \(m.id.padding(toLength: 12, withPad: " ", startingAt: 0)) \(m.name): \(parts.joined(separator: ", "))")
        }

    case "profile":
        guard let id = rest.first else { usage() }
        try DaemonClient.perform(.setProfile(id: id))
        print("Profile → \(id)")

    case "set":
        guard rest.count == 2 else { usage() }
        let st = try DaemonClient.status()
        let fans: [FanStatus] = rest[0] == "all" ? st.fans : (Int(rest[0]).flatMap { i in st.fans.first { $0.index == i } }.map { [$0] } ?? [])
        guard !fans.isEmpty else { fail("no fan '\(rest[0])' (fans: \(st.fans.map { String($0.index) }.joined(separator: ", ")), or 'all')") }
        let value = rest[1].lowercased()
        for f in fans {
            let mode: FanMode?
            if value == "clear" { mode = nil }
            else if value == "auto" { mode = .system }
            else if value.hasSuffix("%"), let p = Double(value.dropLast()) { mode = .fixed(percent: min(max(p, 0), 100)) }
            else if let r = Double(value.replacingOccurrences(of: "rpm", with: "")) {
                mode = .fixed(percent: min(max((r - f.minRPM) / (f.maxRPM - f.minRPM) * 100, 0), 100))
            } else { usage() }
            try DaemonClient.perform(.setFanOverride(fan: f.index, mode: mode))
        }
        print("ok")

    case "boost":
        if rest.first == "off" {
            try DaemonClient.perform(.boost(seconds: nil))
            print("Boost off")
        } else {
            let secs = rest.first.flatMap(parseDuration) ?? 600
            try DaemonClient.perform(.boost(seconds: secs))
            print("Boost for \(formatDuration(secs))")
        }

    case "mod":
        guard rest.count >= 2 else { usage() }
        let on = rest[1] == "on"
        let secs = rest.count > 2 ? parseDuration(rest[2]) : nil
        try DaemonClient.perform(.setModifier(id: rest[0], on: on, seconds: secs))
        print("\(rest[0]) \(on ? "on" : "off (cooldown applies)")")

    case "workloads", "workload":
        let config = try ThermalJSON.decoder().decode(ThermalConfig.self, from: DaemonClient.perform(.getConfig) ?? Data())
        if rest.count == 2, rest[1] == "on" || rest[1] == "off" {
            var rules = config.effectiveWorkloads
            guard let i = rules.firstIndex(where: { $0.id == rest[0] }) else { fail("unknown workload '\(rest[0])'") }
            rules[i].enabled = rest[1] == "on"
            var c = config
            c.workloads = rules
            try DaemonClient.perform(.putConfig(c))
            print("\(rules[i].name): detection \(rest[1])")
        } else {
            let live = Dictionary((try DaemonClient.status().workloads ?? []).map { ($0.ruleID, $0) }, uniquingKeysWith: { a, _ in a })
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
        let config = try ThermalJSON.decoder().decode(ThermalConfig.self, from: DaemonClient.perform(.getConfig) ?? Data())
        if rest.count == 2, rest[1] == "on" || rest[1] == "off" {
            var rules = config.effectiveRules
            guard let i = rules.firstIndex(where: { $0.id == rest[0] }) else { fail("unknown rule '\(rest[0])'") }
            rules[i].enabled = rest[1] == "on"
            var c = config
            c.rules = rules
            try DaemonClient.perform(.putConfig(c))
            print("\(rules[i].name): \(rest[1])")
        } else {
            let st = try DaemonClient.status(detail: true)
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
    case "diag":
        runDiag(rest)

    case "-h", "--help", "help":
        usage()

    default:
        usage()
    }
} catch {
    fail(error)
}
