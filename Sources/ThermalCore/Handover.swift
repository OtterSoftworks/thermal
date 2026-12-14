// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// When Thermal takes the fans from macOS and when it gives them back: the engage delay (a
/// curve must want the fans for a while first) and the release grace (fans idle at minimum for
/// a while before macOS gets them, so the next spike continues smoothly).
///
/// The grace only runs while it's cool: as long as the fallback curve still asks for more than
/// the minimum (e.g. Boost ended at 95 °C on "Apple Auto"), the fans follow that curve and the
/// grace starts once it no longer does. Pure: time is passed in.
public struct HandoverDelays: Sendable {
    public struct Situation: Sendable {
        /// Fans are held by Thermal, or being unlocked.
        public var controlling: Bool
        /// Take control at once (emergency, pins, modifiers): no engage delay.
        public var urgent: Bool
        public var emergency: Bool
        /// What the fallback curve asks for each fan, used while handing back (nil: not needed).
        public var fallback: [FanCommand]?

        public init(controlling: Bool, urgent: Bool, emergency: Bool, fallback: [FanCommand]? = nil) {
            self.controlling = controlling
            self.urgent = urgent
            self.emergency = emergency
            self.fallback = fallback
        }
    }

    /// Since when a curve has wanted the fans while macOS still has them.
    public private(set) var wantSince: Double?
    /// Since when the fans have been idle (cool) while Thermal still holds them.
    public private(set) var idleSince: Double?

    public init() {}

    /// Forget the release grace (the fans go back to macOS another way).
    public mutating func clearIdle() { idleSince = nil }

    /// Adjusts `commands` for the delays. Returns a status note, if any.
    public mutating func apply(_ commands: inout [FanCommand], _ s: Situation, timing: Timing, now: Double) -> String? {
        // The emergency holds 100 % regardless; the delays start fresh once it ends.
        if s.emergency { idleSince = nil; wantSince = nil; return nil }
        if commands.contains(where: { $0 != .system }) {
            idleSince = nil
            guard !s.controlling && !s.urgent else { wantSince = nil; return nil }
            let since = wantSince ?? now
            wantSince = since
            guard now - since < timing.engageDelaySeconds else { return nil }
            commands = Array(repeating: .system, count: commands.count)
            return String(format: "warming, taking control in %.0f s", timing.engageDelaySeconds - (now - since))
        }
        wantSince = nil
        guard s.controlling else { idleSince = nil; return nil }
        // Still warm: keep cooling on the fallback curve; the grace starts once it's cool.
        if let fallback = s.fallback, fallback.contains(where: { $0.percentValue > 0 }) {
            idleSince = nil
            commands = fallback.map { .percent($0.percentValue) }
            return "still warm, cooling before handing back to macOS"
        }
        let since = idleSince ?? now
        idleSince = since
        guard now - since < timing.releaseGraceSeconds else { idleSince = nil; return nil }
        commands = Array(repeating: .percent(0), count: commands.count)
        return String(format: "cool, back to macOS in %.0f s", timing.releaseGraceSeconds - (now - since))
    }
}

extension FanCommand {
    /// The percentage asked for; 0 for `.system`.
    public var percentValue: Double {
        if case .percent(let p) = self { return p }
        return 0
    }
}
