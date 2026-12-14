// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct ConfigError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

extension ThermalConfig {
    /// A config the daemon can run safely: clamps out-of-range numbers, keeps the safety guard
    /// on the CPU/GPU hot spot, disables rules that point at missing profiles or modifiers.
    /// Throws only when there is nothing sensible to run (no profiles, a curve without points).
    /// Used for configs loaded from disk and configs sent by clients.
    public func validated() throws -> ThermalConfig {
        var c = self
        _ = c.migrate()
        guard !c.profiles.isEmpty else { throw ConfigError("config has no profiles") }
        if Set(c.profiles.map(\.id)).count != c.profiles.count { throw ConfigError("profile ids must be unique") }
        if c.profile(c.activeProfile) == nil { c.activeProfile = c.profiles[0].id }

        // Safety: always watches the CPU/GPU hot spot; trigger 80–105 °C, release ≥ 3 °C below.
        var inputs = c.safety.source.inputs
        for g in ["group:cpu", "group:gpu"] where !inputs.contains(g) { inputs.append(g) }
        c.safety.source = SensorSource(inputs, aggregate: .max)
        c.safety.triggerCelsius = c.safety.triggerCelsius.clamped(80, 105, default: 100)
        c.safety.releaseCelsius = c.safety.releaseCelsius.clamped(60, c.safety.triggerCelsius - 3, default: c.safety.triggerCelsius - 10)

        try Limits.check(c)
        for p in c.profiles.indices {
            c.profiles[p].id = Limits.trim(c.profiles[p].id)
            c.profiles[p].name = Limits.trim(c.profiles[p].name)
            for f in c.profiles[p].fans.indices {
                do { c.profiles[p].fans[f] = try c.profiles[p].fans[f].validated() } catch {
                    throw ConfigError("profile '\(c.profiles[p].name)': \(error)")
                }
            }
        }

        for m in c.modifiers.indices {
            var mod = c.modifiers[m]
            mod.id = Limits.trim(mod.id)
            mod.name = Limits.trim(mod.name)
            mod.minPercent = mod.minPercent.clamped(0, 100, default: 0)
            mod.addPercent = mod.addPercent.clamped(0, ModifierEffect.maxTotalAdd, default: 0)
            mod.curveOffset = mod.curveOffset.clamped(0, ModifierEffect.maxTotalOffset, default: 0)
            mod.maxPercent = mod.maxPercent.map { $0.clamped(ModifierEffect.minimumCap, 100, default: 100) }
            mod.cooldown.maxSeconds = mod.cooldown.maxSeconds.clamped(0, 3600, default: 60)
            mod.cooldown.minSeconds = mod.cooldown.minSeconds.clamped(0, mod.cooldown.maxSeconds, default: 0)
            mod.cooldown.untilBelowCelsius = mod.cooldown.untilBelowCelsius.map { $0.clamped(30, 100, default: 60) }
            c.modifiers[m] = mod
        }

        if var t = c.timing {
            t.engageDelaySeconds = t.engageDelaySeconds.clamped(0, 120, default: 5)
            t.releaseGraceSeconds = t.releaseGraceSeconds.clamped(0, 600, default: 60)
            t.rampDownPercentPerSecond = t.rampDownPercentPerSecond.clamped(0, 100, default: 5)
            c.timing = t
        }

        if var rules = c.rules {
            for i in rules.indices {
                let ok: Bool
                switch rules[i].action {
                case .profile(let id): ok = c.profile(id) != nil
                case .modifier(let id): ok = c.modifier(id) != nil
                }
                if !ok { rules[i].enabled = false } // target was deleted
                rules[i].priority = min(max(rules[i].priority, 0), 1000)
                rules[i].name = Limits.trim(rules[i].name)
                rules[i].conditions = rules[i].conditions.map { $0.validated() }
            }
            c.rules = rules
        }

        if var workloads = c.workloads {
            for i in workloads.indices {
                var w = workloads[i]
                w.name = Limits.trim(w.name)
                w.processes = w.processes.map(Limits.trim).filter { !$0.isEmpty }
                w.minCPUPercent = w.minCPUPercent.clamped(1, 10_000, default: 150)
                w.sustainSeconds = w.sustainSeconds.clamped(0, 600, default: 10)
                w.releaseSeconds = w.releaseSeconds.clamped(0, 3600, default: 30)
                if c.modifier(w.modifier) == nil { w.enabled = false }
                workloads[i] = w
            }
            c.workloads = workloads
        }
        c.dismissedSuggestions = c.dismissedSuggestions?.map(Limits.trim)
        return c
    }
}

extension FanMode {
    /// A mode the daemon can run: numbers clamped, curves sorted with at least two points.
    /// Used for profile fans and for fan pins.
    public func validated() throws -> FanMode {
        switch self {
        case .curve(var curve):
            guard curve.points.count <= Limits.curvePoints else { throw ConfigError("a curve has at most \(Limits.curvePoints) points") }
            curve.points = curve.points.filter { $0.celsius.isFinite && $0.percent.isFinite }
                .map { CurvePoint($0.celsius.clamped(20, 110, default: 60), $0.percent.clamped(0, 100, default: 0)) }
                .sorted { $0.celsius < $1.celsius }
            guard curve.points.count >= 2 else { throw ConfigError("a curve needs at least two points") }
            curve.source.inputs = Array(curve.source.inputs.prefix(Limits.listItems).map(Limits.trim))
            if curve.source.inputs.isEmpty { curve.source = .typical }
            curve.smoothingSeconds = curve.smoothingSeconds.clamped(0, 60, default: 8)
            curve.hysteresis = curve.hysteresis.clamped(0, 15, default: 2)
            curve.rampUpPercentPerSecond = curve.rampUpPercentPerSecond.clamped(1, 100, default: 20)
            curve.rampDownPercentPerSecond = curve.rampDownPercentPerSecond.clamped(0.5, 100, default: 5)
            return .curve(curve)
        case .fixed(let pct):
            return .fixed(percent: pct.clamped(0, 100, default: 50))
        case .system:
            return .system
        }
    }
}

extension Condition {
    func validated() -> Condition {
        switch self {
        case .batteryBelow(let p): return .batteryBelow(percent: p.clamped(1, 100, default: 20))
        case .thermalPressure(let level): return .thermalPressure(atLeast: min(max(level, 0), 4))
        case .timeWindow(let from, let to):
            return .timeWindow(fromMinute: min(max(from, 0), 1439), toMinute: min(max(to, 0), 1439))
        case .appRunning(let apps): return .appRunning(Array(apps.prefix(Limits.listItems).map(Limits.trim)))
        case .appFrontmost(let apps): return .appFrontmost(Array(apps.prefix(Limits.listItems).map(Limits.trim)))
        default: return self
        }
    }
}

/// Size limits for configs from clients: generous for real use, small enough that a config
/// can't make the root daemon allocate or store much.
enum Limits {
    static let profiles = 32, modifiers = 32, rules = 128, workloads = 128, fansPerProfile = 8
    static let curvePoints = 32, conditions = 16, listItems = 64, stringLength = 120

    static func trim(_ s: String) -> String { String(s.prefix(stringLength)) }

    static func check(_ c: ThermalConfig) throws {
        func limit(_ n: Int, _ max: Int, _ what: String) throws {
            if n > max { throw ConfigError("too many \(what) (at most \(max))") }
        }
        try limit(c.profiles.count, profiles, "profiles")
        try limit(c.modifiers.count, modifiers, "modifiers")
        try limit(c.rules?.count ?? 0, rules, "rules")
        try limit(c.workloads?.count ?? 0, workloads, "workload rules")
        try limit(c.dismissedSuggestions?.count ?? 0, 1000, "dismissed suggestions")
        for p in c.profiles { try limit(p.fans.count, fansPerProfile, "fans in profile '\(trim(p.name))'") }
        for r in c.rules ?? [] { try limit(r.conditions.count, conditions, "conditions in rule '\(trim(r.name))'") }
        for w in c.workloads ?? [] { try limit(w.processes.count, listItems, "processes in '\(trim(w.name))'") }
    }
}

extension Double {
    /// Clamped to [lo, hi]; NaN/infinite becomes `default` (also clamped).
    func clamped(_ lo: Double, _ hi: Double, default d: Double) -> Double {
        let hi = Swift.max(lo, hi)
        let v = isFinite ? self : d
        return Swift.min(Swift.max(v, lo), hi)
    }
}
