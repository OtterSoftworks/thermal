import Foundation

public enum ThermalService {
    /// launchd label and XPC Mach service name of the root daemon.
    public static let daemonLabel = "local.thermal.daemon"
    public static let configURL = URL(fileURLWithPath: "/Library/Application Support/Thermal/config.json")
}

/// XPC interface of the daemon. Payloads are JSON (`ThermalRequest` → response JSON) so
/// the protocol stays stable while the model evolves.
@objc public protocol ThermalDaemonXPC {
    /// `detail` adds every sensor reading (a full ~140 ms SMC pass, cached 2 s by the daemon).
    /// Menu bar style polling should leave it off.
    func status(detail: Bool, reply: @escaping (Data?) -> Void)
    func perform(_ request: Data, reply: @escaping (Data?, String?) -> Void)
}

public enum ThermalRequest: Codable, Sendable {
    case setProfile(id: String)
    /// Pin a fan to a mode until cleared (nil clears that fan's override).
    case setFanOverride(fan: Int, mode: FanMode?)
    case clearOverrides
    /// Run the boost modifier for `seconds` (nil cancels).
    case boost(seconds: Double?)
    /// Manually switch a modifier on or off (`seconds` nil = until turned off).
    case setModifier(id: String, on: Bool, seconds: Double?)
    case getConfig
    case putConfig(ThermalConfig)
}

public struct FanStatus: Codable, Hashable, Sendable {
    public var index: Int
    public var name: String
    public var actualRPM: Double
    public var targetRPM: Double?
    public var minRPM: Double
    public var maxRPM: Double
    /// "system", "manual" or "unlocking".
    public var control: String
    /// Human-readable description of what drives this fan.
    public var source: String

    public init(index: Int, name: String, actualRPM: Double, targetRPM: Double?, minRPM: Double,
                maxRPM: Double, control: String, source: String) {
        self.index = index
        self.name = name
        self.actualRPM = actualRPM
        self.targetRPM = targetRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
        self.control = control
        self.source = source
    }
}

public struct ActiveModifier: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// "active" or "cooling down".
    public var phase: String
    /// Seconds remaining for timed activations (boost) or the cooldown, if bounded.
    public var remaining: Double?

    public init(id: String, name: String, phase: String, remaining: Double?) {
        self.id = id
        self.name = name
        self.phase = phase
        self.remaining = remaining
    }
}

public struct ThermalStatus: Codable, Sendable {
    public var time: Date
    public var profileID: String
    public var profileName: String
    public var modifiers: [ActiveModifier]
    public var overrides: [Int: FanMode]
    public var emergency: Bool
    /// Why the fans are doing what they are doing, e.g. "Balanced + Build (cooling down)".
    public var reason: String
    public var fans: [FanStatus]
    /// Temperature of the safety/hotspot source.
    public var hotspot: Double?
    public var groups: [String: GroupStat]
    /// Empty unless requested with `detail`.
    public var sensors: [SensorReading]

    public init(time: Date, profileID: String, profileName: String, modifiers: [ActiveModifier],
                overrides: [Int: FanMode], emergency: Bool, reason: String, fans: [FanStatus],
                hotspot: Double?, groups: [String: GroupStat], sensors: [SensorReading]) {
        self.time = time
        self.profileID = profileID
        self.profileName = profileName
        self.modifiers = modifiers
        self.overrides = overrides
        self.emergency = emergency
        self.reason = reason
        self.fans = fans
        self.hotspot = hotspot
        self.groups = groups
        self.sensors = sensors
    }
}

public enum ThermalJSON {
    public static func encoder(pretty: Bool = false) -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
