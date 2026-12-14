// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

// Parsing and formatting shared by fanctl and the app, kept here so it is tested once.

public struct ParseError: Error, CustomStringConvertible, Equatable {
    public let description: String
    public init(_ d: String) { description = d }
}

public enum Parse {
    /// "90s", "15m", "1h", "1.5h"; a bare number is minutes. 1 s … 24 h.
    public static func duration(_ s: String) throws -> Double {
        let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600]
        let text = s.trimmingCharacters(in: .whitespaces).lowercased()
        let seconds: Double? = if let unit = text.last, let mult = units[unit] {
            Double(text.dropLast()).map { $0 * mult }
        } else {
            Double(text).map { $0 * 60 }
        }
        guard let seconds, seconds.isFinite, seconds >= 1, seconds <= 86_400 else {
            throw ParseError("bad duration '\(s)': use e.g. 90s, 15m or 1h (at most 24h)")
        }
        return seconds
    }

    /// "60:0,70:25,85:65,95:100" (°C:percent), sorted by temperature; at least two points,
    /// 20–110 °C, 0–100 %, temperatures at least 1 °C apart.
    public static func curvePoints(_ s: String) throws -> [CurvePoint] {
        var points: [CurvePoint] = []
        for pair in s.split(separator: ",") {
            let v = pair.split(separator: ":", omittingEmptySubsequences: false)
                .map { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard v.count == 2, let c = v[0], let p = v[1], (20...110).contains(c), (0...100).contains(p) else {
                throw ParseError("bad point '\(pair)': use °C:percent, e.g. 70:25 (20–110 °C, 0–100 %)")
            }
            points.append(CurvePoint(c, p))
        }
        guard points.count >= 2 else { throw ParseError("a curve needs at least two points") }
        points.sort { $0.celsius < $1.celsius }
        for (a, b) in zip(points, points.dropFirst()) where b.celsius - a.celsius < 1 {
            throw ParseError("points \(Int(a.celsius)) and \(Int(b.celsius)) °C are too close (at least 1 °C apart)")
        }
        return points
    }

    /// A pin for one fan: "auto" (macOS), "clear" (nil: follow the profile), "55%" or "3000rpm"
    /// (converted to a percentage of the fan's range, clamped).
    public static func fanPin(_ s: String, minRPM: Double, maxRPM: Double) throws -> FanMode? {
        let v = s.lowercased().trimmingCharacters(in: .whitespaces)
        switch v {
        case "clear": return nil
        case "auto": return .system
        default: break
        }
        if v.hasSuffix("%"), let p = Double(v.dropLast()), p.isFinite {
            return .fixed(percent: min(max(p, 0), 100))
        }
        if v.hasSuffix("rpm"), let r = Double(v.dropLast(3)), r.isFinite {
            guard maxRPM > minRPM else { throw ParseError("this fan reports no speed range; use a percentage") }
            return .fixed(percent: min(max((r - minRPM) / (maxRPM - minRPM) * 100, 0), 100))
        }
        throw ParseError("bad fan setting '\(s)': use auto, clear, a percentage (55%) or a speed (3000rpm)")
    }

    public static func onOff(_ s: String) throws -> Bool {
        switch s.lowercased() {
        case "on": return true
        case "off": return false
        default: throw ParseError("expected on or off, got '\(s)'")
        }
    }

    /// Profile id for a new profile name: lowercase letters and digits, anything else "-".
    public static func profileID(fromName name: String) -> String {
        String(name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
    }
}

/// "45s", "2m 05s", "1h 05m".
public func formatDuration(_ s: Double) -> String {
    let t = Int(max(0, s.isFinite ? s : 0))
    return t >= 3600 ? String(format: "%dh %02dm", t / 3600, t % 3600 / 60)
        : t >= 60 ? String(format: "%dm %02ds", t / 60, t % 60) : "\(t)s"
}

public extension Modifier {
    /// "at least 25 % · +10 % · ramps 8 °C earlier · at most 30 %". `delta` formats the
    /// temperature offset (the app passes the user's unit).
    func effectSummary(delta: (Double) -> String = { "\(Int($0)) °C" }) -> String {
        var parts: [String] = []
        if minPercent > 0 { parts.append("at least \(Int(minPercent)) %") }
        if addPercent > 0 { parts.append("+\(Int(addPercent)) %") }
        if curveOffset > 0 { parts.append("ramps \(delta(curveOffset)) earlier") }
        if let cap = maxPercent { parts.append("at most \(Int(cap)) %") }
        return parts.joined(separator: " · ")
    }
}

/// The one-line "what drives the fans and why" in the status.
public struct StatusReason: Sendable {
    public var profileName: String
    public var profileRule: String?
    public var hasOverrides = false
    public var modifiers: [ActiveModifier] = []
    public var emergency = false
    public var unlocking = false
    public var transitionNote: String?
    public var noFans = false

    public init(profileName: String) { self.profileName = profileName }

    public var text: String {
        if noFans { return "This Mac has no fans: Thermal only monitors temperatures" }
        var reason = profileName
        if let profileRule { reason += " (rule: \(profileRule))" }
        if hasOverrides { reason += " + manual override" }
        for m in modifiers {
            reason += " + \(m.name)\(m.phase == "active" ? "" : " (cooling down)")"
            if let why = m.because, m.phase == "active" { reason += " because \(why)" }
        }
        // No temperature here: clients show it in the user's unit.
        if emergency { reason = "EMERGENCY: all fans to max — \(reason)" }
        if unlocking { reason += " · taking control…" }
        if let transitionNote { reason += " · \(transitionNote)" }
        return reason
    }
}
