// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

// MARK: - Context

/// Everything rules can look at. The daemon fills the system part (power, lid, thermal
/// pressure, clock); the menu bar app reports the user-session part (apps, call, displays),
/// from event notifications, whenever it changes.
public struct AutomationContext: Codable, Hashable, Sendable {
    public var onBattery = false
    /// 0–100, nil if there is no battery.
    public var batteryPercent: Double?
    public var lowPowerMode = false
    /// ProcessInfo.ThermalState raw value: 0 nominal, 1 fair, 2 serious, 3 critical.
    public var thermalPressure = 0
    public var lidClosed = false
    /// Minutes since local midnight.
    public var minuteOfDay = 0
    public var user = UserContext()

    public init() {}
}

/// Reported by the menu bar app (needs a user session). Empty until the app has reported.
public struct UserContext: Codable, Hashable, Sendable {
    /// Bundle identifiers and names of running GUI apps.
    public var runningApps: Set<String> = []
    /// Bundle identifier and name of the frontmost app.
    public var frontmostApp: [String] = []
    /// A camera or microphone is in use (a call or meeting).
    public var inCall = false
    public var externalDisplays = 0
    /// When the app last reported; rules on user context are ignored if this is stale.
    public var reportedAt: Date?

    public init() {}
}

// MARK: - Rules

public enum Condition: Codable, Hashable, Sendable {
    case onBattery
    case onPower
    case batteryBelow(percent: Double)
    case lowPowerMode
    /// macOS thermal pressure at or above a level (2 = serious).
    case thermalPressure(atLeast: Int)
    case lidClosed
    case externalDisplay
    case inCall
    /// Any of these apps (bundle id or name) is running.
    case appRunning([String])
    /// Any of these apps is frontmost.
    case appFrontmost([String])
    /// Between two times of day (minutes since midnight); may wrap past midnight.
    case timeWindow(fromMinute: Int, toMinute: Int)

    public func isTrue(in c: AutomationContext) -> Bool {
        switch self {
        case .onBattery: return c.onBattery
        case .onPower: return !c.onBattery
        case .batteryBelow(let p): return c.onBattery && (c.batteryPercent ?? 100) < p
        case .lowPowerMode: return c.lowPowerMode
        case .thermalPressure(let level): return c.thermalPressure >= level
        case .lidClosed: return c.lidClosed
        case .externalDisplay: return c.user.externalDisplays > 0
        case .inCall: return c.user.inCall
        case .appRunning(let apps): return apps.contains { c.user.runningApps.contains($0) }
        case .appFrontmost(let apps): return apps.contains { c.user.frontmostApp.contains($0) }
        case .timeWindow(let from, let to):
            if from == to { return true } // "08:00 to 08:00" = all day
            return from < to ? (c.minuteOfDay >= from && c.minuteOfDay < to)
                : (c.minuteOfDay >= from || c.minuteOfDay < to)
        }
    }

    /// Needs the menu bar app's report.
    public var needsUserContext: Bool {
        switch self {
        case .externalDisplay, .inCall, .appRunning, .appFrontmost: return true
        default: return false
        }
    }

    public var description: String {
        func hm(_ m: Int) -> String { String(format: "%02d:%02d", m / 60, m % 60) }
        switch self {
        case .onBattery: return "on battery"
        case .onPower: return "on power adapter"
        case .batteryBelow(let p): return "battery below \(Int(p.isFinite ? min(max(p, 0), 100) : 0)) %"
        case .lowPowerMode: return "Low Power Mode on"
        case .thermalPressure(let l): return "macOS thermal pressure \(l >= 3 ? "critical" : l == 2 ? "serious" : "fair") or higher"
        case .lidClosed: return "lid closed"
        case .externalDisplay: return "external display connected"
        case .inCall: return "camera or microphone in use"
        case .appRunning(let a): return "\(a.joined(separator: " or ")) running"
        case .appFrontmost(let a): return "\(a.joined(separator: " or ")) in front"
        case .timeWindow(let f, let t): return "between \(hm(f)) and \(hm(t))"
        }
    }
}

public enum RuleAction: Codable, Hashable, Sendable {
    /// Use this base profile (the highest-priority matching profile rule wins).
    case profile(String)
    /// Switch this modifier on (stacks; its cooldown applies when the rule stops matching).
    case modifier(String)
}

/// "When all conditions hold, do the action."
public struct AutomationRule: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    /// Higher wins when several profile rules match.
    public var priority: Int
    public var conditions: [Condition]
    public var action: RuleAction

    public init(id: String, name: String, enabled: Bool = true, priority: Int, conditions: [Condition], action: RuleAction) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.priority = priority
        self.conditions = conditions
        self.action = action
    }

    /// Whether one condition holds now (nil: unknown, because the app's report is missing or old).
    public static func holds(_ condition: Condition, in c: AutomationContext, userContextFresh: Bool) -> Bool? {
        if condition.needsUserContext && !userContextFresh { return nil }
        return condition.isTrue(in: c)
    }

    public func matches(_ c: AutomationContext, userContextFresh: Bool) -> Bool {
        guard enabled, !conditions.isEmpty else { return false }
        if !userContextFresh, conditions.contains(where: \.needsUserContext) { return false }
        return conditions.allSatisfy { $0.isTrue(in: c) }
    }
}

// MARK: - Engine

/// Evaluates rules into a base profile and modifiers, and arbitrates with manual choices:
/// a profile picked by hand wins until the set of matching rules changes (you plug in, the
/// call ends…), then the rules decide again.
public struct RuleEngine: Sendable {
    public struct Result: Hashable, Sendable {
        /// Profile chosen by a rule, nil when no profile rule matches (use the default).
        public var profile: String?
        /// The rule that chose it.
        public var profileRule: AutomationRule?
        public var modifiers: Set<String>
        /// IDs of all matching rules.
        public var matching: [String]
        /// True while a hand-picked profile overrides the matching profile rules.
        public var pinned: Bool = false
    }

    /// Matching profile rules last tick (the pin is cleared when this set changes).
    private var lastProfileKey: Set<String>?
    /// Whether any profile rule matched last tick (before the pin is applied).
    private var profileRuleMatches = false
    /// Profile picked by hand while rules were matching.
    public private(set) var manualPin: String?

    public init() {}

    /// The user context counts for 10 minutes after the app's last report (it reports on
    /// every change; a quit app's report must not keep a call cap forever).
    public static let userContextLifetime: TimeInterval = 600

    public static func userContextFresh(_ c: AutomationContext, now: Date) -> Bool {
        c.user.reportedAt.map { now.timeIntervalSince($0) < userContextLifetime } ?? false
    }

    public mutating func evaluate(_ rules: [AutomationRule], context: AutomationContext, now: Date) -> Result {
        let fresh = Self.userContextFresh(context, now: now)
        let matching = rules.filter { $0.matches(context, userContextFresh: fresh) }
        let ids = matching.map(\.id).sorted()

        // The pin lasts until the *profile* rules that match change. Modifier rules (a call
        // starting) don't count, nor does the app's report going stale (e.g. after a long
        // sleep): rules that need it keep their previous state for this comparison.
        var key = Set<String>()
        for r in rules where r.enabled {
            guard case .profile = r.action else { continue }
            if !fresh && r.conditions.contains(where: \.needsUserContext) {
                if lastProfileKey?.contains(r.id) == true { key.insert(r.id) }
            } else if r.matches(context, userContextFresh: fresh) {
                key.insert(r.id)
            }
        }
        if let last = lastProfileKey, last != key { manualPin = nil }
        lastProfileKey = key

        var profileRule: AutomationRule?
        var modifiers = Set<String>()
        for r in matching {
            switch r.action {
            case .profile:
                if r.priority > (profileRule?.priority ?? Int.min) { profileRule = r }
            case .modifier(let id):
                modifiers.insert(id)
            }
        }
        var profile: String?
        if case .profile(let id)? = profileRule?.action { profile = id }
        profileRuleMatches = profileRule != nil
        let pinned = manualPin != nil && profileRuleMatches
        if pinned { profile = nil; profileRule = nil }
        return Result(profile: profile, profileRule: profileRule, modifiers: modifiers, matching: ids, pinned: pinned)
    }

    /// Called when the user picks a profile by hand. If a profile rule matches, the manual
    /// choice wins until the matching profile rules change (picking again keeps it pinned).
    public mutating func userPickedProfile() {
        manualPin = profileRuleMatches ? "manual" : nil
    }
}

// MARK: - Built-in rules

extension BuiltIn {
    public static let rules: [AutomationRule] = [
        AutomationRule(id: "call", name: "Quiet during calls", priority: 100,
                       conditions: [.inCall], action: .modifier("call")),
        AutomationRule(id: "pressure", name: "Cool hard under thermal pressure", priority: 90,
                       conditions: [.thermalPressure(atLeast: 2)], action: .profile("performance")),
        AutomationRule(id: "battery", name: "Silent on battery", enabled: false, priority: 50,
                       conditions: [.onBattery], action: .profile("silent")),
        AutomationRule(id: "desk", name: "Desk mode: lid closed with a display", enabled: false, priority: 40,
                       conditions: [.lidClosed, .externalDisplay, .onPower], action: .profile("performance")),
        AutomationRule(id: "night", name: "Quiet at night", enabled: false, priority: 30,
                       conditions: [.timeWindow(fromMinute: 22 * 60, toMinute: 8 * 60)], action: .profile("silent")),
    ]
}
