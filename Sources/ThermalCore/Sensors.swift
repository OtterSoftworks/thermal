import Foundation

public struct SensorReading: Codable, Hashable, Sendable {
    /// "smc:<key>" or "hid:<product name>".
    public var id: String
    public var name: String
    public var group: String
    public var celsius: Double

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
        }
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
}
