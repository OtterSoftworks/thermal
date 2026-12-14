// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct SensorReading: Codable, Hashable, Sendable {
    /// "smc:<key>" or "hid:<product name>".
    public var id: String
    public var name: String
    public var group: String
    public var celsius: Double
    /// Set when the sensor did not report this time (power-gated) and the last value is held:
    /// seconds since it last reported.
    public var heldSeconds: Double?

    public init(id: String, name: String, group: String, celsius: Double) {
        self.id = id
        self.name = name
        self.group = group
        self.celsius = celsius
    }
}

public struct GroupStat: Codable, Hashable, Sendable {
    public var count: Int
    public var min: Double
    public var mean: Double
    public var max: Double
}

/// One tick's worth of sensor readings.
public struct SensorSnapshot: Sendable {
    public let readings: [SensorReading]
    private let byID: [String: Double]
    private let byGroup: [String: [Double]]

    public init(_ readings: [SensorReading]) {
        self.readings = readings
        var ids: [String: Double] = [:]
        var groups: [String: [Double]] = [:]
        for r in readings {
            ids[r.id] = r.celsius
            for g in SensorCatalog.groups(containing: r.group) { groups[g, default: []].append(r.celsius) }
        }
        byID = ids
        byGroup = groups
    }

    /// Resolves a source (sensor IDs and "group:" references) to one temperature.
    /// Returns nil if none of its inputs have a reading.
    public func value(_ source: SensorSource) -> Double? {
        var values: [Double] = []
        for input in source.inputs {
            if input.hasPrefix("group:") {
                values += byGroup[String(input.dropFirst(6))] ?? []
            } else if let v = byID[input] {
                values.append(v)
            }
        }
        guard !values.isEmpty else { return nil }
        switch source.aggregate {
        case .max: return values.max()
        case .mean: return values.reduce(0, +) / Double(values.count)
        case .typical: return typicalValue(source)
        }
    }

    /// See `Aggregate.typical`. Categories are the readings' own groups (cpu.p, cpu.e, gpu…).
    private func typicalValue(_ source: SensorSource) -> Double? {
        var groups: Set<String> = []
        var perCategory: [String: [Double]] = [:]
        for input in source.inputs where input.hasPrefix("group:") {
            groups.insert(String(input.dropFirst(6)))
        }
        for r in readings {
            let byGroup = SensorCatalog.groups(containing: r.group).contains { groups.contains($0) }
            if byGroup || source.inputs.contains(r.id) { perCategory[r.group, default: []].append(r.celsius) }
        }
        return perCategory.values.compactMap { vs -> Double? in
            guard let hi = vs.max() else { return nil }
            let mean = vs.reduce(0, +) / Double(vs.count)
            return Swift.max(mean, hi - Aggregate.typicalHotSpotMargin)
        }.max()
    }

    /// The hottest reading among a source's inputs (for showing *where* the heat is).
    public func hottest(_ source: SensorSource) -> SensorReading? {
        var groups: Set<String> = []
        var ids: Set<String> = []
        for input in source.inputs {
            if input.hasPrefix("group:") { groups.insert(String(input.dropFirst(6))) } else { ids.insert(input) }
        }
        return readings
            .filter { r in ids.contains(r.id) || SensorCatalog.groups(containing: r.group).contains { groups.contains($0) } }
            .max { $0.celsius < $1.celsius }
    }

    public var groupStats: [String: GroupStat] {
        byGroup.mapValues { v in
            GroupStat(count: v.count, min: v.min() ?? 0, mean: v.reduce(0, +) / Double(max(v.count, 1)), max: v.max() ?? 0)
        }
    }
}

/// Names and groups for this Mac's sensors.
///
/// The per-key layout on the M4 Pro does not match published tables (e.g. Stats), so
/// the catalog classifies by key family, which was verified under load:
/// - `Tpx*` / `Tex*`: the SMC's own per-cluster aggregates. Their max matched the max of
///   every P/E sensor through idle, full load and cooldown (`fanctl diag aggr`), so the
///   control groups "cpu.p"/"cpu.e" use only these: ~16 reads instead of ~110.
/// - Other `Tp*` / `Te*`: per-core detail ("cpu.p.core"/"cpu.e.core"), for display only.
///   Idle cores read exactly 40.0.
/// - `Tg*`: GPU. `Ts*`: SoC. HID `PMU tdie*`: die sensors (they lag under load, and are
///   slow to read: ~85 ms wall per HID pass).
public enum SensorCatalog {
    /// Readings outside this range are dropped as invalid (e.g. HID `PMU tdev*` reads −9200 °C).
    public static let plausible: ClosedRange<Double> = -20...150

    /// Silicon groups whose sensors read near 0 °C while power-gated
    /// (M4 Pro GPU keys read −4…4 °C at idle), so they need a realistic floor.
    static let siliconGroups: Set<String> = ["cpu.p", "cpu.e", "cpu.p.core", "cpu.e.core", "gpu", "soc", "die", "memory"]

    /// Whether a reading is a real temperature. Exactly 0.0 marks an unused key.
    public static func isValid(_ celsius: Double, group: String) -> Bool {
        guard plausible.contains(celsius), celsius != 0 else { return false }
        return !siliconGroups.contains(group) || celsius >= 10
    }

    /// Parent groups: a reading in "cpu.p" also counts toward "cpu".
    public static func groups(containing group: String) -> [String] {
        switch group {
        case "cpu.p", "cpu.e": [group, "cpu"]
        default: [group]
        }
    }

    public static func describe(smcKey key: String) -> (name: String, group: String)? {
        let known: [String: (String, String)] = [
            "TB0T": ("Battery 1", "battery"), "TB1T": ("Battery 2", "battery"), "TB2T": ("Battery 3", "battery"),
            "TW0P": ("Airport proximity", "other"),
        ]
        if let k = known[key] { return k }
        let family = key.prefix(2)
        switch family {
        case "Tp": return key.hasPrefix("Tpx") ? ("CPU P-cluster summary \(key)", "cpu.p") : ("CPU P-core \(key)", "cpu.p.core")
        case "Te": return key.hasPrefix("Tex") ? ("CPU E-cluster summary \(key)", "cpu.e") : ("CPU E-core \(key)", "cpu.e.core")
        case "Tg": return ("GPU \(key)", "gpu")
        case "Ts": return ("SoC \(key)", "soc")
        case "Tm": return ("Memory \(key)", "memory")
        case "TH": return ("SSD \(key)", "storage")
        default: return ("Sensor \(key)", "other")
        }
    }

    public static func describe(hidName name: String) -> (name: String, group: String)? {
        if name.hasPrefix("PMU tdie") { return ("Die \(name.dropFirst(8))", "die") }
        if name.hasPrefix("PMU tdev") { return nil } // invalid on M4 Pro
        if name.hasPrefix("PMU tcal") { return nil } // calibration constant
        if name.hasPrefix("gas gauge battery") { return ("Battery gas gauge", "battery") }
        if name.hasPrefix("NAND") { return ("SSD NAND", "storage") }
        return (name, "other")
    }

    public static let groupNames: [String: String] = [
        "cpu": "CPU", "cpu.p": "CPU performance cores", "cpu.e": "CPU efficiency cores",
        "cpu.p.core": "P-core sensors (detail)", "cpu.e.core": "E-core sensors (detail)",
        "gpu": "GPU", "soc": "SoC", "die": "Die (PMU)", "memory": "Memory",
        "battery": "Battery", "storage": "SSD", "other": "Other",
    ]
}

/// Which sensors the control loop actually needs, derived from the config. The daemon reads
/// only these each tick; everything else is read only while a client is showing it.
public struct SensorNeed: Equatable, Sendable {
    /// Leaf groups ("cpu" is expanded to "cpu.p" and "cpu.e").
    public var groups: Set<String> = []
    public var ids: Set<String> = []

    public init() {}

    public mutating func add(_ source: SensorSource) {
        for input in source.inputs {
            if input.hasPrefix("group:") {
                let g = String(input.dropFirst(6))
                groups.formUnion(g == "cpu" ? ["cpu.p", "cpu.e"] : [g])
            } else {
                ids.insert(input)
            }
        }
    }
}

extension ThermalConfig {
    public var sensorNeed: SensorNeed {
        var need = SensorNeed()
        need.add(safety.source)
        for p in profiles {
            for case .curve(let c) in p.fans { need.add(c.source) }
        }
        for m in modifiers { need.add(m.cooldown.source) }
        need.add(.hotspot) // fallback curve
        return need
    }

    /// `sensorNeed` plus the sources of pinned (override) curves.
    public func sensorNeed(overrides: [FanMode]) -> SensorNeed {
        var need = sensorNeed
        for case .curve(let c) in overrides { need.add(c.source) }
        return need
    }
}

/// Keeps a temperature on screen for sensors that are powered down.
///
/// Gated parts either vanish (GPU, clusters) or, for per-core keys, read a 40.0 placeholder.
/// Instead of dropping them or printing "idle", each sensor shows its recent average (an
/// ~8 s EMA of its real readings), marked with `heldSeconds`. While held, the value cools
/// toward the live average of its own group (an idle core settles near its neighbours) and
/// never warms. Sensors that vanished entirely are dropped after `dropSeconds`.
public struct SensorHold: Sendable {
    public var dropSeconds: Double
    public var averagingSeconds = 8.0
    public var settleSeconds = 30.0

    private struct State: Sendable {
        var reading: SensorReading
        var average: Smoother
        var shown: Double
        var lastReal: Double
        var lastUpdate: Double
    }

    private var state: [String: State] = [:]

    public init(dropSeconds: Double = 600) { self.dropSeconds = dropSeconds }

    /// Per-core keys read exactly 40.0 while their core sleeps.
    public static func isPlaceholder(_ r: SensorReading) -> Bool {
        r.group.hasSuffix(".core") && r.celsius == 40
    }

    public mutating func apply(_ snapshot: SensorSnapshot, now: Double) -> SensorSnapshot {
        var liveByGroup: [String: [Double]] = [:]
        for r in snapshot.readings where !Self.isPlaceholder(r) { liveByGroup[r.group, default: []].append(r.celsius) }
        let liveMean = liveByGroup.mapValues { $0.reduce(0, +) / Double($0.count) }

        var out: [SensorReading] = []
        var seen = Set<String>()
        for r in snapshot.readings {
            seen.insert(r.id)
            if !Self.isPlaceholder(r) {
                var st = state[r.id] ?? State(reading: r, average: Smoother(seconds: averagingSeconds),
                                              shown: r.celsius, lastReal: now, lastUpdate: now)
                if now - st.lastReal > averagingSeconds {
                    // Back from idle: its old average is stale (it may have been 74 °C when it
                    // slept). Start over from the fresh reading instead of blending with it.
                    st.average = Smoother(seconds: averagingSeconds)
                }
                st.reading = r
                st.average.update(r.celsius, now: now)
                st.shown = st.average.value ?? r.celsius
                st.lastReal = now
                st.lastUpdate = now
                state[r.id] = st
                out.append(r) // live sensors show their live value
            } else if let held = hold(r.id, group: r.group, liveMean: liveMean, now: now) {
                out.append(held)
            } else {
                out.append(r) // idle and never seen active: no history to show
            }
        }
        for id in Array(state.keys) where !seen.contains(id) {
            guard let st = state[id] else { continue }
            if now - st.lastReal > dropSeconds { state[id] = nil; continue }
            if let held = hold(id, group: st.reading.group, liveMean: liveMean, now: now) { out.append(held) }
        }
        return SensorSnapshot(out)
    }

    private mutating func hold(_ id: String, group: String, liveMean: [String: Double], now: Double) -> SensorReading? {
        guard var st = state[id] else { return nil }
        if let target = liveMean[group], target < st.shown {
            let alpha = 1 - exp(-max(0, now - st.lastUpdate) / settleSeconds)
            st.shown += alpha * (target - st.shown)
        }
        st.lastUpdate = now
        state[id] = st
        var r = st.reading
        r.celsius = st.shown
        r.heldSeconds = now - st.lastReal
        return r
    }
}
