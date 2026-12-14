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

        for p in c.profiles.indices {
            for f in c.profiles[p].fans.indices {
                switch c.profiles[p].fans[f] {
                case .curve(var curve):
                    curve.points = curve.points.filter { $0.celsius.isFinite && $0.percent.isFinite }
                        .map { CurvePoint($0.celsius.clamped(20, 110, default: 60), $0.percent.clamped(0, 100, default: 0)) }
                        .sorted { $0.celsius < $1.celsius }
                    guard curve.points.count >= 2 else {
                        throw ConfigError("profile '\(c.profiles[p].name)': a curve needs at least two points")
                    }
                    if curve.source.inputs.isEmpty { curve.source = .typical }
                    curve.smoothingSeconds = curve.smoothingSeconds.clamped(0, 60, default: 8)
                    curve.hysteresis = curve.hysteresis.clamped(0, 15, default: 2)
                    curve.rampUpPercentPerSecond = curve.rampUpPercentPerSecond.clamped(1, 100, default: 20)
                    curve.rampDownPercentPerSecond = curve.rampDownPercentPerSecond.clamped(0.5, 100, default: 5)
                    c.profiles[p].fans[f] = .curve(curve)
                case .fixed(let pct):
                    c.profiles[p].fans[f] = .fixed(percent: pct.clamped(0, 100, default: 50))
                case .system:
                    break
                }
            }
        }

        for m in c.modifiers.indices {
            var mod = c.modifiers[m]
            mod.minPercent = mod.minPercent.clamped(0, 100, default: 0)
            mod.addPercent = mod.addPercent.clamped(0, ModifierEffect.maxTotalAdd, default: 0)
            mod.curveOffset = mod.curveOffset.clamped(0, ModifierEffect.maxTotalOffset, default: 0)
            mod.maxPercent = mod.maxPercent.map { $0.clamped(0, 100, default: 100) }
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
            }
            c.rules = rules
        }
        return c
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
