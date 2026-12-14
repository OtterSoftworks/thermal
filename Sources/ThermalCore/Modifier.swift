// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// How long a modifier stays in effect after its trigger goes away.
/// It ends at the first of: the temperature drops below `untilBelowCelsius`, or
/// `maxSeconds` pass. It is always held for at least `minSeconds`.
public struct Cooldown: Codable, Hashable, Sendable {
    public var untilBelowCelsius: Double?
    public var source: SensorSource
    public var minSeconds: Double
    public var maxSeconds: Double

    public init(untilBelowCelsius: Double? = nil, source: SensorSource = .typical, minSeconds: Double, maxSeconds: Double) {
        self.untilBelowCelsius = untilBelowCelsius
        self.source = source
        self.minSeconds = minSeconds
        self.maxSeconds = maxSeconds
    }
}

/// A stackable adjustment on top of the active profile, e.g. a detected workload
/// (Rust build, Docker), a boost, or a call. Any number can be active at once.
public struct Modifier: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// Fans run at least this fast while active.
    public var minPercent: Double
    /// Added to the curve's output.
    public var addPercent: Double
    /// Added to the measured temperature before the curve: the fans ramp as if it
    /// were this much hotter, so they start before the heat arrives.
    public var curveOffset: Double
    /// Fans run no faster than this (e.g. quiet during calls). Safety still overrides it.
    public var maxPercent: Double?
    public var cooldown: Cooldown

    public init(id: String, name: String, minPercent: Double = 0, addPercent: Double = 0,
                curveOffset: Double = 0, maxPercent: Double? = nil, cooldown: Cooldown) {
        self.id = id
        self.name = name
        self.minPercent = minPercent
        self.addPercent = addPercent
        self.curveOffset = curveOffset
        self.maxPercent = maxPercent
        self.cooldown = cooldown
    }
}

/// The combined effect of every active modifier.
/// Stacking rules: offsets and additions sum (each capped), minimums take the highest,
/// caps take the lowest. So Docker + Rust ramp earlier than either one alone,
/// and a call cap still applies on top of both.
public struct ModifierEffect: Equatable, Sendable {
    public static let maxTotalOffset = 20.0
    public static let maxTotalAdd = 50.0

    public var curveOffset = 0.0
    public var addPercent = 0.0
    public var minPercent = 0.0
    public var maxPercent: Double?

    public init() {}

    /// Combines tracked entries. A cooling-down modifier keeps only what raises the fans: its cap
    /// is lifted the moment it stops being active (the cooldown exists to let the Mac cool, which
    /// a cap would work against).
    public static func combine(_ entries: [ModifierTracker.Entry]) -> ModifierEffect {
        combine(entries.map { e in
            guard case .coolingDown = e.phase else { return e.modifier }
            var m = e.modifier
            m.maxPercent = nil
            return m
        })
    }

    public static func combine(_ modifiers: [Modifier]) -> ModifierEffect {
        var e = ModifierEffect()
        for m in modifiers {
            e.curveOffset += m.curveOffset
            e.addPercent += m.addPercent
            e.minPercent = Swift.max(e.minPercent, m.minPercent)
            if let cap = m.maxPercent { e.maxPercent = Swift.min(e.maxPercent ?? cap, cap) }
        }
        e.curveOffset = Swift.min(e.curveOffset, maxTotalOffset)
        e.addPercent = Swift.min(e.addPercent, maxTotalAdd)
        return e
    }

    /// True when the effect raises fan speed, so a fan left to macOS must be taken over.
    public var raisesSpeed: Bool { curveOffset > 0 || addPercent > 0 || minPercent > 0 }

    /// The steady-state output of `curve` at `celsius` under this effect, exactly as the
    /// controller computes it (without smoothing, hysteresis and ramp limits). nil means the fan
    /// is left to macOS. Used for the effective-curve overlay in the app.
    public func effectivePercent(_ curve: Curve, at celsius: Double) -> Double? {
        // Mirrors FanControlState.step (step 3).
        let t = celsius + curveOffset
        if t < curve.startCelsius && !raisesSpeed {
            return curve.below == .system ? nil : apply(to: 0)
        }
        return apply(to: curve.percent(at: t))
    }

    /// Applies the effect to a curve/fixed output percentage (before ramp limiting). A floor
    /// beats a cap: raising the fans is the safe direction (Boost during a call is 100 %).
    public func apply(to percent: Double) -> Double {
        var p = percent + addPercent
        if let cap = maxPercent { p = Swift.min(p, cap) }
        p = Swift.max(p, minPercent)
        return Swift.min(Swift.max(p, 0), 100)
    }

    /// Caps give way as the temperature nears the emergency trigger: from `capLiftMargin`
    /// below it the cap rises linearly, and 2 °C below the trigger it is gone. Without this a
    /// cap would hold until the emergency and then cycle between 100 % and the cap.
    public func liftingCap(at temperature: Double?, safety: Safety) -> ModifierEffect {
        guard let cap = maxPercent, let t = temperature else { return self }
        let start = safety.triggerCelsius - Self.capLiftMargin
        guard t > start else { return self }
        let fraction = Swift.min(1, (t - start) / (Self.capLiftMargin - 2))
        var e = self
        e.maxPercent = fraction >= 1 ? nil : cap + (100 - cap) * fraction
        return e
    }

    public static let capLiftMargin = 10.0
    /// Lowest cap a modifier may set (validation clamps to it).
    public static let minimumCap = 20.0
}

/// Tracks which modifiers are active or cooling down, tick by tick.
public struct ModifierTracker: Sendable {
    public enum Phase: Equatable, Sendable {
        case active(since: Double)
        case coolingDown(since: Double)
    }

    public struct Entry: Equatable, Sendable {
        public let modifier: Modifier
        public let phase: Phase
    }

    public private(set) var phases: [String: Phase] = [:]

    public init() {}

    /// - Parameters:
    ///   - triggered: IDs of modifiers whose trigger is true right now.
    ///   - modifiers: all configured modifiers, for their cooldown settings.
    ///   - temperature: reads a source's temperature (nil if unavailable).
    /// - Returns: every modifier that is in effect (active or cooling down).
    public mutating func update(
        triggered: Set<String>,
        modifiers: [Modifier],
        temperature: (SensorSource) -> Double?,
        now: Double
    ) -> [Entry] {
        var result: [Entry] = []
        for m in modifiers {
            let next: Phase?
            if triggered.contains(m.id) {
                if case .active(let since)? = phases[m.id] { next = .active(since: since) } else { next = .active(since: now) }
            } else if !m.raisesSpeed {
                // Nothing to cool down from: a cap (or a no-op) ends the moment its trigger does.
                next = nil
            } else {
                switch phases[m.id] {
                case .active?:
                    next = Self.cooldownEnded(m.cooldown, elapsed: 0, temperature: temperature) ? nil : .coolingDown(since: now)
                case .coolingDown(let since)?:
                    next = Self.cooldownEnded(m.cooldown, elapsed: now - since, temperature: temperature) ? nil : .coolingDown(since: since)
                case nil:
                    next = nil
                }
            }
            phases[m.id] = next
            if let next { result.append(Entry(modifier: m, phase: next)) }
        }
        // Forget modifiers that were removed from the config.
        let ids = Set(modifiers.map(\.id))
        phases = phases.filter { ids.contains($0.key) }
        return result
    }

    static func cooldownEnded(_ c: Cooldown, elapsed: Double, temperature: (SensorSource) -> Double?) -> Bool {
        if elapsed < c.minSeconds { return false }
        if elapsed >= c.maxSeconds { return true }
        if let target = c.untilBelowCelsius, let t = temperature(c.source), t < target { return true }
        return false
    }
}

extension Modifier {
    /// True when it raises fan speed in any way (offset, raise, floor). Only these have a cooldown.
    public var raisesSpeed: Bool { curveOffset > 0 || addPercent > 0 || minPercent > 0 }
}
