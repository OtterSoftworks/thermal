// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What the daemon should do with one fan this tick.
public enum FanCommand: Equatable, Sendable {
    /// Leave the fan to macOS.
    case system
    /// Hold the fan at this percentage of its [min, max] RPM range.
    case percent(Double)
}

/// Per-fan control state. Pure and deterministic: time is passed in, and there is no I/O.
///
/// Pipeline per tick for a curve:
/// EMA smoothing → hysteresis → modifier temperature offset → curve → modifiers
/// (add / min / cap) → ramp limit.
public struct FanControlState: Sendable {
    public private(set) var smoothed: Double?
    public private(set) var effective: Double?
    public private(set) var percent: Double?
    private var lastTime: Double?

    public init() {}

    public mutating func reset() {
        smoothed = nil
        effective = nil
        percent = nil
        lastTime = nil
    }

    /// - Parameters:
    ///   - fallback: curve used when the mode is `.system` but modifiers need control
    ///     (e.g. a build starts while on "Apple Auto").
    public mutating func step(
        mode: FanMode,
        effect: ModifierEffect,
        fallback: Curve,
        temperature: (SensorSource) -> Double?,
        now: Double
    ) -> FanCommand {
        let dt = lastTime.map { Swift.min(Swift.max(now - $0, 0), 10) } ?? 0
        lastTime = now

        var mode = mode
        if case .system = mode {
            guard effect.raisesSpeed || effect.maxPercent != nil else {
                reset()
                return .system
            }
            mode = .curve(fallback)
        }

        switch mode {
        case .system:
            return .system // unreachable: handled above

        case .fixed(let p):
            smoothed = nil
            effective = nil
            let target = effect.apply(to: p)
            percent = target
            return .percent(target)

        case .curve(let curve):
            // Fail safe: no readings for the source means macOS takes over.
            guard let raw = temperature(curve.source) else {
                reset()
                return .system
            }

            // 1. EMA smoothing (the first sample initialises it).
            let s: Double
            if let prev = smoothed, curve.smoothingSeconds > 0 {
                let alpha = 1 - exp(-dt / curve.smoothingSeconds)
                s = prev + alpha * (raw - prev)
            } else {
                s = raw
            }
            smoothed = s

            // 2. Hysteresis: rise immediately; fall only once the temperature is `hysteresis` below.
            let e = Swift.min(Swift.max(effective ?? s, s), s + curve.hysteresis)
            effective = e

            // 3. Curve with modifiers.
            let t = e + effect.curveOffset
            let target: Double
            if t < curve.startCelsius && !effect.raisesSpeed {
                if curve.below == .system {
                    percent = nil
                    return .system
                }
                target = effect.apply(to: 0)
            } else {
                target = effect.apply(to: curve.percent(at: t))
            }

            // 4. Ramp limit (fast up, slow down). Coming from macOS control, start at the target.
            guard let prev = percent else {
                percent = target
                return .percent(target)
            }
            let limit = (target > prev ? curve.rampUpPercentPerSecond : curve.rampDownPercentPerSecond) * dt
            let next = prev + Swift.min(Swift.max(target - prev, -limit), limit)
            percent = next
            return .percent(next)
        }
    }
}

/// Latches an emergency (all fans at max) above the trigger temperature until the
/// temperature falls below the release temperature.
public struct EmergencyGuard: Sendable {
    public private(set) var active = false

    public init() {}

    public mutating func update(temperature: Double?, safety: Safety) -> Bool {
        guard let t = temperature else { return active }
        if active {
            if t < safety.releaseCelsius { active = false }
        } else if t >= safety.triggerCelsius {
            active = true
        }
        return active
    }
}

/// Time-aware exponential moving average, for display values that should not jump with
/// momentary single-core bursts.
public struct Smoother: Sendable {
    public let seconds: Double
    public private(set) var value: Double?
    private var lastTime: Double?

    public init(seconds: Double) { self.seconds = seconds }

    @discardableResult
    public mutating func update(_ sample: Double?, now: Double) -> Double? {
        guard let sample else { return value }
        if let v = value, let t = lastTime, seconds > 0 {
            let alpha = 1 - exp(-max(0, now - t) / seconds)
            value = v + alpha * (sample - v)
        } else {
            value = sample
        }
        lastTime = now
        return value
    }
}

public enum Trend: String, Codable, Sendable {
    case rising, stable, falling

    /// Glucose-meter style arrows: unambiguous at menu bar size.
    public var arrow: String {
        switch self {
        case .rising: "↑"
        case .stable: "→"
        case .falling: "↓"
        }
    }
}

/// Classifies a (smoothed) temperature as rising, stable or falling, with hysteresis so the
/// arrow doesn't flicker around the threshold.
///
/// The rate compares the average of the first and the last 10 s of a one-minute window, so it
/// reads like "how much it changed over the last minute": a sudden 3 °C jump shows as about
/// 3 °C/min, not as the jump divided by a few seconds. Single noisy readings barely move it.
public struct TrendTracker: Sendable {
    public var windowSeconds: Double = 60
    /// History needed before there is a rate at all.
    public var minimumSeconds: Double = 30
    /// Length of the averaged stretch at each end of the window.
    public var edgeSeconds: Double = 10
    /// Rate (°C/min) needed to call it rising/falling.
    public var enterRate: Double = 2
    /// Rate (°C/min) below which it counts as stable again.
    public var exitRate: Double = 1

    public private(set) var trend: Trend = .stable
    /// Current rate in °C per minute (nil until there is enough history).
    public private(set) var rate: Double?
    private var samples: [(t: Double, v: Double)] = []

    public init() {}

    /// Starts over (e.g. the value now comes from another sensor group).
    public mutating func reset() {
        samples.removeAll()
        rate = nil
        trend = .stable
    }

    @discardableResult
    public mutating func update(_ value: Double?, now: Double) -> Trend {
        guard let value else { return trend }
        samples.append((now, value))
        samples.removeAll { now - $0.t > windowSeconds }
        guard let first = samples.first, now - first.t >= minimumSeconds else { return trend }
        let edge = min(edgeSeconds, (now - first.t) / 3)
        let head = samples.filter { $0.t <= first.t + edge }
        let tail = samples.filter { $0.t >= now - edge }
        func mean(_ xs: [(t: Double, v: Double)]) -> (t: Double, v: Double) {
            (xs.map(\.t).reduce(0, +) / Double(xs.count), xs.map(\.v).reduce(0, +) / Double(xs.count))
        }
        let (h, t) = (mean(head), mean(tail))
        guard t.t > h.t else { return trend }
        let r = (t.v - h.v) / (t.t - h.t) * 60
        rate = r
        switch trend {
        case .stable:
            if r >= enterRate { trend = .rising } else if r <= -enterRate { trend = .falling }
        case .rising:
            if r <= -enterRate { trend = .falling } else if r < exitRate { trend = .stable }
        case .falling:
            if r >= enterRate { trend = .rising } else if r > -exitRate { trend = .stable }
        }
        return trend
    }
}

/// Calm, human-readable temperatures for the UI (never used for control).
///
/// Each category is described by its **average** (what the part as a whole is doing) plus its
/// **hot spot** (the single hottest sensor): one core bursting does not mean the CPU is hot.
///
/// Apple Silicon clusters power-gate at idle: their keys then read a 40.0 placeholder or drop
/// out entirely. Every display group is smoothed; a gated group keeps its history and eases
/// toward the coolest active group (physically what happens); the named "hottest" category
/// only changes when another is clearly warmer; and the trend follows the continuous maximum
/// of the averages, so a change of source never reads as a temperature change.
public struct DisplayTemperatures: Sendable {
    /// "cpu" is P and E clusters combined (what people read); P/E stay available as detail.
    /// Control does NOT use this: `Aggregate.typical` keeps P and E apart so cool E-cores
    /// can't dilute a hot P-cluster.
    public static let groups = ["cpu", "cpu.p", "cpu.e", "gpu", "soc"]
    public static let hottestCandidates = ["cpu", "gpu"]

    public var smoothingSeconds = 8.0
    public var switchMargin = 2.0
    public var forgetAfterSeconds = 120.0

    /// Smoothed average per group (also for groups that are currently gated).
    public private(set) var values: [String: Double] = [:]
    /// Smoothed hot spot (max) per group.
    public private(set) var peaks: [String: Double] = [:]
    /// Groups reporting right now.
    public private(set) var active: Set<String> = []
    public private(set) var hottestGroup: String?
    public private(set) var trend = TrendTracker()

    private var averageSmoothers: [String: Smoother] = [:]
    private var peakSmoothers: [String: Smoother] = [:]
    private var lastSeen: [String: Double] = [:]

    public init() {}

    /// The hottest category's smoothed average.
    public var hottest: Double? { hottestGroup.flatMap { values[$0] } }

    public mutating func update(_ snapshot: SensorSnapshot, now: Double) {
        let stats = snapshot.groupStats
        let present = Self.groups.filter { $0 != "cpu" }.compactMap { g in stats[g].map { (g, $0.mean) } }
        let cold = present.map(\.1).min()
        active = Set(present.map(\.0))

        for g in Self.groups {
            var avg = averageSmoothers[g] ?? Smoother(seconds: smoothingSeconds)
            var peak = peakSmoothers[g] ?? Smoother(seconds: smoothingSeconds)
            if let st = stats[g] {
                if let seen = lastSeen[g], now - seen > smoothingSeconds {
                    // Reactivated after being gated: the held value is only an estimate; start
                    // from the real reading rather than blending the estimate into it.
                    avg = Smoother(seconds: smoothingSeconds)
                    peak = Smoother(seconds: smoothingSeconds)
                }
                avg.update(st.mean, now: now)
                peak.update(st.max, now: now)
                lastSeen[g] = now
            } else if let seen = lastSeen[g], now - seen < forgetAfterSeconds,
                      let a = avg.value, let p = peak.value {
                avg.update(min(a, cold ?? a), now: now) // gated: cools, never warms
                peak.update(min(p, cold ?? p), now: now)
            } else {
                averageSmoothers[g] = nil; peakSmoothers[g] = nil
                values[g] = nil; peaks[g] = nil; lastSeen[g] = nil
                continue
            }
            averageSmoothers[g] = avg; peakSmoothers[g] = peak
            values[g] = avg.value; peaks[g] = peak.value
        }

        let candidates = Self.hottestCandidates.compactMap { g in values[g].map { (g, $0) } }
        if let top = candidates.max(by: { $0.1 < $1.1 }) {
            if let cur = hottestGroup, let curValue = values[cur], top.1 < curValue + switchMargin {
                // keep the current source
            } else {
                // Another group's temperature: its offset from the old one is not a change.
                if hottestGroup != nil { trend.reset() }
                hottestGroup = top.0
            }
            if let g = hottestGroup, let v = values[g] { trend.update(v, now: now) }
        } else {
            hottestGroup = nil
        }
    }
}

/// Final stage before the fans: limits how fast each fan's percentage may fall, so the end of a
/// boost, a modifier switching off or the release grace eases down instead of dropping from
/// 100 % to minimum at once. Rises pass through. `.system` resets the fan's state.
public struct RampDownLimiter: Sendable {
    private var output: [Int: Double] = [:]
    private var lastTime: Double?

    public init() {}

    /// True while some fan is still easing toward a lower target.
    public private(set) var isEasing = false

    public mutating func apply(_ commands: inout [FanCommand], percentPerSecond rate: Double, now: Double) {
        let dt = max(0, now - (lastTime ?? now))
        lastTime = now
        isEasing = false
        for i in commands.indices {
            guard case .percent(let target) = commands[i] else { output[i] = nil; continue }
            var value = target
            if let prev = output[i], target < prev, rate > 0 {
                value = max(target, prev - rate * dt)
                if value > target + 0.01 { isEasing = true }
            }
            output[i] = value
            commands[i] = .percent(value)
        }
    }
}

/// Converts a fan percentage to RPM within the fan's limits.
public func rpm(forPercent percent: Double, min: Double, max: Double) -> Double {
    let p = Swift.min(Swift.max(percent, 0), 100) / 100
    return (min + p * (max - min)).rounded()
}
