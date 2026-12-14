// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum ThermalService {
    /// launchd label and XPC Mach service name of the root daemon.
    public static let daemonLabel = "nl.ottersoftware.thermal.daemon"
    public static let configURL = URL(fileURLWithPath: "/Library/Application Support/Thermal/config.json")
}

/// XPC interface of the daemon. Payloads are JSON (`ThermalRequest` → response JSON) so
/// the protocol stays stable while the model evolves.
@objc public protocol ThermalDaemonXPC {
    /// `detail` adds every sensor reading (a full ~140 ms SMC pass, cached 2 s by the daemon).
    /// Menu bar style polling should leave it off.
    func status(detail: Bool, reply: @escaping @Sendable (Data?) -> Void)
    func perform(_ request: Data, reply: @escaping @Sendable (Data?, String?) -> Void)
    /// Subscribes the calling connection to `ThermalClientXPC.summaryChanged` pushes and replies
    /// with the current summary. Pushes are sent only when the summary changes meaningfully,
    /// so an idle menu bar app costs nothing between changes.
    func subscribe(reply: @escaping @Sendable (Data?) -> Void)
    /// The last `seconds` of history (≤ 24 h), downsampled to ≤ `maxPoints`: a `HistoryReply`.
    func history(seconds: Double, maxPoints: Int, reply: @escaping @Sendable (Data?) -> Void)
}

/// Exported by clients that subscribe.
@objc public protocol ThermalClientXPC {
    func summaryChanged(_ summary: Data)
}

/// Fan tools that write to the SMC and would fight over the fans. Matched against process names
/// (lowercased, first 32 characters), including their privileged helpers.
public enum FanToolConflicts {
    public static let known: [(pattern: String, name: String)] = [
        ("macs fan control", "Macs Fan Control"), ("macsfancontrol", "Macs Fan Control"),
        ("tg pro", "TG Pro"), ("tgpro", "TG Pro"), ("tunabelly", "TG Pro"),
        ("smcfancontrol", "smcFanControl"), ("smc fan control", "smcFanControl"),
        ("istat menus", "iStat Menus (if its fan control is on)"), ("istatmenus", "iStat Menus (if its fan control is on)"),
    ]

    public static func find(in processNames: [String]) -> [String] {
        var found: [String] = []
        for name in processNames {
            let n = name.lowercased()
            for k in known where n.contains(k.pattern) && !found.contains(k.name) { found.append(k.name) }
        }
        return found.sorted()
    }
}

/// The few values a menu bar label needs.
public struct ThermalSummary: Codable, Equatable, Sendable {
    /// Smoothed hotspot (see `ThermalStatus.hotspotSmoothed`).
    public var hotspot: Double?
    public var hotspotSource: String?
    public var trend: Trend?
    public var maxRPM: Double
    public var emergency: Bool
    public var boosting: Bool
    public var profileID: String
    /// macOS thermal pressure (0 nominal … 3 critical).
    public var pressure: Int?
    /// Names of modifiers switched on automatically (detection or a rule), active phase only.
    public var autoModifiers: [String]?
    /// Name of the rule that set the profile, if any.
    public var profileRule: String?
    /// Set when the last self-check failed: fan control may not work on this macOS version.
    public var selfTestFailure: String?
    /// The daemon's `ThermalVersion.current` (nil from daemons before 0.3).
    public var daemonVersion: String?
    /// The saved settings could not be used and were reset (see `ThermalStatus.configNotice`).
    public var configNotice: String?
    /// Other fan tools found running, or "another program" when our targets get overwritten.
    public var conflicts: [String]?
    /// Smoothed CPU / GPU averages (for a menu bar label showing one of them).
    public var cpu: Double?
    public var gpu: Double?

    public init(hotspot: Double?, hotspotSource: String? = nil, trend: Trend? = nil, maxRPM: Double, emergency: Bool, boosting: Bool, profileID: String) {
        self.hotspot = hotspot
        self.hotspotSource = hotspotSource
        self.trend = trend
        self.maxRPM = maxRPM
        self.emergency = emergency
        self.boosting = boosting
        self.profileID = profileID
    }

    public init(_ status: ThermalStatus) {
        self.init(hotspot: status.hotspotSmoothed ?? status.hotspot, hotspotSource: status.hotspotSource, trend: status.hotspotTrend, maxRPM: status.fans.map(\.actualRPM).max() ?? 0,
                  emergency: status.emergency, boosting: status.modifiers.contains { $0.id == "boost" },
                  profileID: status.profileID)
        cpu = status.displayGroups?["cpu"] ?? status.groups["cpu"]?.mean
        gpu = status.displayGroups?["gpu"] ?? status.groups["gpu"]?.mean
        conflicts = status.conflicts
        profileRule = status.profileRule
        daemonVersion = status.daemonVersion
        configNotice = status.configNotice
        if let r = status.selfTest, r.passed == false {
            selfTestFailure = r.firstFailure.map { "\($0.name): \($0.detail)" }
        }
        // pressure and autoModifiers are push-only; callers carry them over.
    }

    /// Whether a subscriber should be told: ≥ 1 °C, ≥ 100 rpm, fans starting/stopping, or any flag.
    public func differsMeaningfully(from old: ThermalSummary?) -> Bool {
        guard let old else { return true }
        if emergency != old.emergency || boosting != old.boosting || profileID != old.profileID
            || hotspotSource != old.hotspotSource || trend != old.trend || pressure != old.pressure
            || autoModifiers != old.autoModifiers || profileRule != old.profileRule
            || conflicts != old.conflicts || selfTestFailure != old.selfTestFailure
            || daemonVersion != old.daemonVersion || configNotice != old.configNotice { return true }
        if (maxRPM < 1) != (old.maxRPM < 1) || abs(maxRPM - old.maxRPM) >= 100 { return true }
        func moved(_ a: Double?, _ b: Double?) -> Bool {
            switch (a, b) {
            case (nil, nil): return false
            case let (x?, y?): return abs(x - y) >= 1
            default: return true
            }
        }
        return moved(hotspot, old.hotspot) || moved(cpu, old.cpu) || moved(gpu, old.gpu)
    }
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
    /// The menu bar app's view of the user session (apps, call, displays), sent on change.
    case setUserContext(UserContext)
    /// Run the fan control self-check (spins the fans for ~15 s). Progress and result appear
    /// in `ThermalStatus.selfTest`.
    case runSelfTest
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
    /// Cooling down: ends early once the source drops below this.
    public var untilBelowCelsius: Double?
    /// Cooling down: guaranteed to last at least this much longer.
    public var minRemaining: Double?
    /// Why it is on when switched by workload detection, e.g. "rustc ×10, cargo · 870 % CPU".
    public var because: String?
    /// What switches it on: "manual", "detected", "rule:<name>". While cooling down: what last did.
    public var triggers: [String]?

    public init(id: String, name: String, phase: String, remaining: Double?,
                untilBelowCelsius: Double? = nil, minRemaining: Double? = nil) {
        self.id = id
        self.name = name
        self.phase = phase
        self.remaining = remaining
        self.untilBelowCelsius = untilBelowCelsius
        self.minRemaining = minRemaining
    }

    /// E.g. "active · 4m10s left", "cooling down until < 60 °C or 1m55s",
    /// "cooling down · at least 12s, then until < 60 °C or 1m55s".
    public func phaseText(temperature: (Double) -> String, duration: (Double) -> String) -> String {
        guard phase == "cooling down" else {
            return remaining.map { "active · \(duration($0)) left" } ?? "active"
        }
        var s = "cooling down"
        if let m = minRemaining, m >= 1 { s += " · at least \(duration(m)), then" }
        switch (untilBelowCelsius, remaining) {
        case let (t?, r?): s += " until < \(temperature(t)) or \(duration(r))"
        case let (t?, nil): s += " until < \(temperature(t))"
        case let (nil, r?): s += " for \(duration(r))"
        default: break
        }
        return s
    }
}

public struct ThermalStatus: Codable, Sendable {
    public var time: Date
    public var profileID: String
    public var profileName: String
    public var modifiers: [ActiveModifier]
    /// Workload rules that currently see matching processes (active or still below threshold).
    public var workloads: [WorkloadMatch]?
    /// Automation rules whose conditions hold right now (IDs), and the one choosing the profile.
    public var matchingRules: [String]?
    public var profileRule: String?
    /// Per rule id: whether each condition holds now (nil = unknown). Only these booleans are
    /// shared, not the context itself (which lists the user's running apps).
    public var conditionHolds: [String: [Bool?]]?
    /// Other fan tools found running (see ThermalSummary.conflicts).
    public var conflicts: [String]?
    /// True while your profile pick overrides a matching profile rule.
    public var profilePinned: Bool?
    /// The last (or running) self-check.
    public var selfTest: SelfTestReport?
    /// The daemon's `ThermalVersion.current` (nil from daemons before 0.3).
    public var daemonVersion: String?
    /// Set when the saved settings could not be used and the defaults were loaded instead
    /// (cleared once a new config is saved).
    public var configNotice: String?
    /// Learn mode: busy processes no workload rule knows (not dismissed).
    public var suggestions: [WorkloadSuggestion]?
    /// The profile picked in the menu/CLI (the default when no rule decides).
    public var defaultProfileID: String?
    public var overrides: [Int: FanMode]
    public var emergency: Bool
    /// Why the fans are doing what they are doing, e.g. "Balanced + Build (cooling down)".
    public var reason: String
    public var fans: [FanStatus]
    /// Temperature of the safety/hotspot source (raw, spiky: single cores burst briefly).
    public var hotspot: Double?
    /// Smoothed *average* of the hottest category (CPU P-cores, E-cores or GPU): what to show
    /// people. The raw single-sensor maximum is `hotspot`.
    public var hotspotSmoothed: Double?
    /// Display name of the sensor group that is currently hottest, e.g. "CPU performance cores".
    public var hotspotSource: String?
    /// Direction of `hotspotSmoothed`, and its slope in °C/min.
    public var hotspotTrend: Trend?
    public var hotspotRate: Double?
    /// Smoothed per-group temperatures for display (see `DisplayTemperatures`), and which of
    /// those groups are powered (not gated) right now.
    public var displayGroups: [String: Double]?
    /// Smoothed hot spot (max) per display group.
    public var displayPeaks: [String: Double]?
    /// The default curve input right now (`SensorSource.typical`).
    public var typical: Double?
    public var activeGroups: [String]?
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
        self.workloads = nil
        self.matchingRules = nil
        self.profileRule = nil
        self.conditionHolds = nil
        self.conflicts = nil
        self.profilePinned = nil
        self.selfTest = nil
        self.suggestions = nil
        self.defaultProfileID = nil
        self.overrides = overrides
        self.emergency = emergency
        self.reason = reason
        self.fans = fans
        self.hotspot = hotspot
        self.hotspotSmoothed = nil
        self.hotspotSource = nil
        self.hotspotTrend = nil
        self.hotspotRate = nil
        self.displayGroups = nil
        self.displayPeaks = nil
        self.typical = nil
        self.activeGroups = nil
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
