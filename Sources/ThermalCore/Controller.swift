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

/// Converts a fan percentage to RPM within the fan's limits.
public func rpm(forPercent percent: Double, min: Double, max: Double) -> Double {
    let p = Swift.min(Swift.max(percent, 0), 100) / 100
    return (min + p * (max - min)).rounded()
}
