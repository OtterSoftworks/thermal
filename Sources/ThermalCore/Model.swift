import Foundation

// MARK: - Sensor sources

public enum Aggregate: String, Codable, Sendable, CaseIterable {
    case max, mean
}

/// A temperature input for a curve: sensor IDs ("smc:Tp1i", "hid:PMU tdie1") and/or
/// group references ("group:cpu"), combined into one value.
public struct SensorSource: Codable, Hashable, Sendable {
    public var inputs: [String]
    public var aggregate: Aggregate

    public init(_ inputs: [String], aggregate: Aggregate = .max) {
        self.inputs = inputs
        self.aggregate = aggregate
    }

    /// Hottest CPU or GPU sensor. Measured on the M4 Pro to react fastest under load.
    public static let hotspot = SensorSource(["group:cpu", "group:gpu"], aggregate: .max)
}

// MARK: - Curves

public struct CurvePoint: Codable, Hashable, Sendable {
    public var celsius: Double
    /// 0–100 % of the fan's [min, max] RPM range.
    public var percent: Double

    public init(_ celsius: Double, _ percent: Double) {
        self.celsius = celsius
        self.percent = percent
    }
}

/// What a curve does while the temperature is below its first point.
public enum IdleBehavior: String, Codable, Sendable {
    /// Hand the fan back to macOS (on Apple Silicon this usually means fans off at idle).
    case system
    /// Hold the fan at its minimum RPM.
    case minimum
}

public struct Curve: Codable, Hashable, Sendable {
    public var source: SensorSource
    public var points: [CurvePoint]
    public var below: IdleBehavior
    /// EMA time constant applied to the source temperature.
    public var smoothingSeconds: Double
    /// A falling temperature must drop this far before the fan slows down.
    public var hysteresis: Double
    public var rampUpPercentPerSecond: Double
    public var rampDownPercentPerSecond: Double

    public init(
        source: SensorSource = .hotspot,
        points: [CurvePoint],
        below: IdleBehavior = .system,
        smoothingSeconds: Double = 4,
        hysteresis: Double = 3,
        rampUpPercentPerSecond: Double = 20,
        rampDownPercentPerSecond: Double = 3
    ) {
        self.source = source
        self.points = points
        self.below = below
        self.smoothingSeconds = smoothingSeconds
        self.hysteresis = hysteresis
        self.rampUpPercentPerSecond = rampUpPercentPerSecond
        self.rampDownPercentPerSecond = rampDownPercentPerSecond
    }

    public var startCelsius: Double { points.map(\.celsius).min() ?? 0 }

    /// Piecewise-linear interpolation, clamped to the first/last point.
    public func percent(at celsius: Double) -> Double {
        let pts = points.sorted { $0.celsius < $1.celsius }
        guard let first = pts.first, let last = pts.last else { return 0 }
        if celsius <= first.celsius { return first.percent }
        if celsius >= last.celsius { return last.percent }
        for (a, b) in zip(pts, pts.dropFirst()) where celsius <= b.celsius {
            let span = b.celsius - a.celsius
            guard span > 0 else { return b.percent }
            return a.percent + (celsius - a.celsius) / span * (b.percent - a.percent)
        }
        return last.percent
    }
}

// MARK: - Fan modes and profiles

public enum FanMode: Hashable, Sendable {
    /// macOS controls the fan.
    case system
    /// A fixed speed, 0–100 % of [min, max] RPM.
    case fixed(percent: Double)
    case curve(Curve)
}

extension FanMode: Codable {
    private enum Kind: String, Codable { case system, fixed, curve }
    private enum Keys: String, CodingKey { case type, percent, curve }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .system: self = .system
        case .fixed: self = .fixed(percent: try c.decode(Double.self, forKey: .percent))
        case .curve: self = .curve(try c.decode(Curve.self, forKey: .curve))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .system: try c.encode(Kind.system, forKey: .type)
        case .fixed(let p): try c.encode(Kind.fixed, forKey: .type); try c.encode(p, forKey: .percent)
        case .curve(let curve): try c.encode(Kind.curve, forKey: .type); try c.encode(curve, forKey: .curve)
        }
    }
}

/// A base configuration: one mode per fan. Exactly one profile is active at a time;
/// workloads stack on top of it as `Modifier`s.
public struct Profile: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var symbol: String
    /// Mode per fan index; fans beyond the list use the last entry.
    public var fans: [FanMode]

    public init(id: String, name: String, symbol: String, fans: [FanMode]) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.fans = fans
    }

    public func mode(forFan index: Int) -> FanMode {
        guard !fans.isEmpty else { return .system }
        return fans[min(index, fans.count - 1)]
    }
}

// MARK: - Safety

public struct Safety: Codable, Hashable, Sendable {
    public var source: SensorSource
    /// At or above this temperature every fan goes to 100 %, overriding everything.
    public var triggerCelsius: Double
    /// The emergency ends once the temperature falls below this.
    public var releaseCelsius: Double

    public init(source: SensorSource = .hotspot, triggerCelsius: Double = 100, releaseCelsius: Double = 90) {
        self.source = source
        self.triggerCelsius = triggerCelsius
        self.releaseCelsius = releaseCelsius
    }
}

// MARK: - Config

public struct ThermalConfig: Codable, Hashable, Sendable {
    public var version: Int
    public var profiles: [Profile]
    public var activeProfile: String
    public var modifiers: [Modifier]
    public var safety: Safety

    public init(version: Int = 1, profiles: [Profile], activeProfile: String, modifiers: [Modifier], safety: Safety) {
        self.version = version
        self.profiles = profiles
        self.activeProfile = activeProfile
        self.modifiers = modifiers
        self.safety = safety
    }

    public func profile(_ id: String) -> Profile? { profiles.first { $0.id == id } }
    public func modifier(_ id: String) -> Modifier? { modifiers.first { $0.id == id } }

    public static let `default` = ThermalConfig(
        profiles: BuiltIn.profiles,
        activeProfile: BuiltIn.balanced.id,
        modifiers: BuiltIn.modifiers,
        safety: Safety()
    )
}

// MARK: - Built-in presets

public enum BuiltIn {
    public static let apple = Profile(id: "apple", name: "Apple Auto", symbol: "apple.logo", fans: [.system])

    /// Lets macOS handle idle (fans off), then ramps gently and late.
    public static let silent = Profile(id: "silent", name: "Silent", symbol: "moon.fill", fans: [
        .curve(Curve(points: [.init(70, 0), .init(80, 20), .init(90, 55), .init(97, 100)],
                     smoothingSeconds: 8, rampDownPercentPerSecond: 2)),
    ])

    /// Starts earlier than Apple (which kept fans off up to ~69 °C under full load on the M4 Pro).
    public static let balanced = Profile(id: "balanced", name: "Balanced", symbol: "circle.lefthalf.filled", fans: [
        .curve(Curve(points: [.init(60, 0), .init(70, 25), .init(85, 65), .init(95, 100)])),
    ])

    /// Fans always on, ramping early to keep clocks up during sustained load.
    public static let performance = Profile(id: "performance", name: "Performance", symbol: "bolt.fill", fans: [
        .curve(Curve(points: [.init(50, 10), .init(62, 40), .init(75, 80), .init(85, 100)],
                     below: .minimum, rampUpPercentPerSecond: 30)),
    ])

    public static let max = Profile(id: "max", name: "Full Blast", symbol: "wind", fans: [.fixed(percent: 100)])

    public static let profiles = [apple, silent, balanced, performance, max]

    public static let boost = Modifier(id: "boost", name: "Boost", minPercent: 100,
                                       cooldown: Cooldown(minSeconds: 0, maxSeconds: 0))

    public static let build = Modifier(id: "build", name: "Build", minPercent: 25, curveOffset: 8,
                                       cooldown: Cooldown(untilBelowCelsius: 60, minSeconds: 20, maxSeconds: 120))

    public static let call = Modifier(id: "call", name: "Call", maxPercent: 30,
                                      cooldown: Cooldown(minSeconds: 0, maxSeconds: 0))

    public static let modifiers = [boost, build, call]
}
