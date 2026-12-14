// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Everything the app can be told to do from outside: thermal:// URLs (Shortcuts "Open URL",
/// `open thermal://…`, Raycast/Alfred) and global hotkeys.
public enum ThermalAction: Equatable, Sendable {
    case boostToggle
    case boost(minutes: Double?) // nil = stop
    case nextProfile
    case profile(String)
    case modifier(String, on: Bool, minutes: Double?)
    case clearPins
    /// A page of the main window by name ("overview", "sensors", …); the app ignores unknown names.
    case open(String?)

    /// thermal://boost[?minutes=15] · thermal://boost/off · thermal://boost/toggle
    /// thermal://profile/<id> · thermal://profile/next
    /// thermal://modifier/<id>/on[?minutes=30] · thermal://modifier/<id>/off
    /// thermal://pins/clear · thermal://open[/overview|sensors|control|settings]
    public init?(url: URL) {
        guard url.scheme?.lowercased() == "thermal" else { return nil }
        let parts = ([url.host].compactMap { $0 } + url.pathComponents.filter { $0 != "/" }).map { $0.lowercased() }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let rawMinutes = query.first { $0.name == "minutes" }?.value
        let minutes = rawMinutes.flatMap(Double.init)
        if rawMinutes != nil {
            guard let m = minutes, m.isFinite, m > 0, m <= 24 * 60 else { return nil } // 1 min … 24 h
        }
        switch parts.first {
        case "boost":
            switch parts.dropFirst().first {
            case nil, "on": self = .boost(minutes: minutes ?? 15)
            case "off", "stop": self = .boost(minutes: nil)
            case "toggle": self = .boostToggle
            default: return nil
            }
        case "profile":
            guard parts.count == 2 else { return nil }
            self = parts[1] == "next" ? .nextProfile : .profile(parts[1])
        case "modifier", "mod":
            guard parts.count == 3, parts[2] == "on" || parts[2] == "off" else { return nil }
            self = .modifier(parts[1], on: parts[2] == "on", minutes: minutes)
        case "pins":
            guard parts.dropFirst().first == "clear" else { return nil }
            self = .clearPins
        case "open", nil:
            self = .open(parts.dropFirst().first)
        default:
            return nil
        }
    }

    /// Only opening the window is harmless; everything else changes the fans (and so needs the
    /// user's permission when it comes from a link).
    public var changesFans: Bool {
        if case .open = self { return false }
        return true
    }
}
