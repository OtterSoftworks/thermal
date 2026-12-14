// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import CSMC
import Foundation
import ThermalCore

/// Reads temperature sensors efficiently.
///
/// Cost on the M4 Pro (measured with `fanctl diag bench`): each SMC key read is a round trip
/// to the SMC coprocessor (~100+ µs), so the reader enumerates keys once and then reads only
/// the keys a `Plan` asks for, in a single allocation-free C loop. The HID client is cached
/// in C.
public final class SensorReader {
    public struct Key: Sendable {
        public let code: UInt32
        public let key: String
        public let id: String
        public let name: String
        public let group: String
    }

    /// A precomputed selection of sensors to read.
    public struct Plan {
        fileprivate let indices: [Int]
        fileprivate let codes: [UInt32]
        fileprivate let hidGroups: Set<String>?
        fileprivate let hidIDs: Set<String>
        public var smcKeyCount: Int { codes.count }
        public var readsHID: Bool { hidGroups.map { !$0.isEmpty } ?? true || !hidIDs.isEmpty }
    }

    private let smc: SMC
    public let keys: [Key]
    private var values: [Double]

    /// HID-backed groups (die, battery gas gauge, SSD NAND).
    private static let hidGroups: Set<String> = ["die", "battery", "storage", "other"]

    public init() throws {
        let smc = try SMC()
        self.smc = smc
        // Enumerate once: temperature keys are the "T*" keys of type flt.
        keys = ((try? smc.allKeys()) ?? []).compactMap { key in
            guard key.hasPrefix("T"), (try? smc.keyInfo(key))?.type == "flt ",
                  let d = SensorCatalog.describe(smcKey: key) else { return nil }
            return Key(code: FourCC.encode(key), key: key, id: "smc:\(key)", name: d.name, group: d.group)
        }
        values = Array(repeating: .nan, count: keys.count)
    }

    /// Everything: for UIs and `fanctl sensors`.
    public lazy var fullPlan: Plan = plan(for: nil)

    /// - Parameter need: nil reads every sensor.
    public func plan(for need: SensorNeed?) -> Plan {
        let indices = keys.indices.filter { i in
            guard let need else { return true }
            return need.groups.contains(keys[i].group) || need.ids.contains(keys[i].id)
        }
        return Plan(
            indices: indices,
            codes: indices.map { keys[$0].code },
            hidGroups: need.map { $0.groups.intersection(Self.hidGroups) },
            hidIDs: need?.ids.filter { $0.hasPrefix("hid:") } ?? []
        )
    }

    public func read(_ plan: Plan) -> SensorSnapshot {
        var out: [SensorReading] = []
        out.reserveCapacity(plan.codes.count + 16)
        smc.readFloats(plan.codes, into: &values)
        for (slot, i) in plan.indices.enumerated() {
            let v = values[slot], k = keys[i]
            guard !v.isNaN, SensorCatalog.isValid(v, group: k.group) else { continue }
            out.append(SensorReading(id: k.id, name: k.name, group: k.group, celsius: v))
        }
        if plan.readsHID {
            // HID sensors appear several times under the same name; keep the hottest of each.
            var hid: [String: Double] = [:]
            for t in HIDThermal.read() where SensorCatalog.plausible.contains(t.celsius) {
                hid[t.name] = max(hid[t.name] ?? -.infinity, t.celsius)
            }
            for (name, v) in hid {
                guard let d = SensorCatalog.describe(hidName: name), SensorCatalog.isValid(v, group: d.group) else { continue }
                let id = "hid:\(name)"
                if let groups = plan.hidGroups, !groups.contains(d.group), !plan.hidIDs.contains(id) { continue }
                out.append(SensorReading(id: id, name: d.name, group: d.group, celsius: v))
            }
        }
        return SensorSnapshot(out)
    }
}
