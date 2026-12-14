// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The last stages of a control tick, after the curves: a brief sensor gap holds the previous
/// commands, the handover delays (engage delay, release grace), the emergency (all fans 100 %),
/// the self-check, a longer sensor gap ("blind": fans back to macOS) and the ramp-down easing.
///
/// Pure: the daemon passes in what it measured and applies the result (driver, logging,
/// aborting the self-check). Precedence: sensors missing for `blindAfter` (macOS, with its own
/// thermal management, takes the fans, even in an emergency) > emergency (100 %, also through
/// a brief gap) > self-check > handover delays and easing.
public struct CommandPipeline: Sendable {
    public private(set) var handover = HandoverDelays()
    public private(set) var rampDown = RampDownLimiter()
    /// Since when the safety source has been unreadable.
    public private(set) var noDataSince: Double?
    /// The final commands of the previous run.
    public private(set) var previous: [FanCommand]

    /// How long the safety source may be unreadable before the fans go back to macOS.
    public static let blindAfter: Double = 5

    public init(fanCount: Int) {
        previous = Array(repeating: .system, count: fanCount)
    }

    /// Before sleep (the fans have been released): forget every timer and the last commands,
    /// so a wake starts like a fresh launch instead of from hour-old state.
    public mutating func reset() {
        self = CommandPipeline(fanCount: previous.count)
    }

    public struct Input {
        /// What the curves, pins and modifiers ask for.
        public var curve: [FanCommand]
        /// The safety source (hotspot) could not be read.
        public var safetyMissing: Bool
        public var emergency: Bool
        /// Take control without the engage delay (pins, modifiers).
        public var urgent: Bool
        /// The driver holds fans or is unlocking them.
        public var controlling: Bool
        public var timing: Timing
        public var now: Double
        /// The mixed fallback curve, followed while handing back warm fans.
        public var fallback: () -> [FanCommand]
        public var selfTestRunning = false
        /// Advances the self-check; nil when it has finished.
        public var selfTestStep: () -> [FanCommand]? = { nil }

        public init(curve: [FanCommand], safetyMissing: Bool, emergency: Bool, urgent: Bool, controlling: Bool,
                    timing: Timing, now: Double, fallback: @escaping () -> [FanCommand]) {
            self.curve = curve
            self.safetyMissing = safetyMissing
            self.emergency = emergency
            self.urgent = urgent
            self.controlling = controlling
            self.timing = timing
            self.now = now
            self.fallback = fallback
        }
    }

    public struct Output: Equatable, Sendable {
        public var commands: [FanCommand]
        public var note: String?
        /// The safety source has been missing for `blindAfter`: macOS has the fans.
        public var blind = false
        /// The self-check must stop, and why.
        public var abortSelfTest: String?
    }

    public mutating func run(_ input: Input) -> Output {
        let now = input.now
        if input.safetyMissing { noDataSince = noDataSince ?? now } else { noDataSince = nil }
        let blind = noDataSince.map { now - $0 >= Self.blindAfter } ?? false
        let holding = input.safetyMissing && !blind

        // A brief gap: keep doing what we did.
        var commands = holding ? previous : input.curve
        let handingBack = input.controlling && !commands.contains { $0 != .system }
        let situation = HandoverDelays.Situation(
            controlling: input.controlling, urgent: input.emergency || input.urgent, emergency: input.emergency,
            fallback: handingBack ? input.fallback() : nil)
        var out = Output(commands: [])
        out.note = handover.apply(&commands, situation, timing: input.timing, now: now)
        if holding { out.note = "sensor data missing, holding" }
        if input.emergency { commands = Array(repeating: .percent(100), count: commands.count) }

        if input.selfTestRunning {
            if input.emergency { out.abortSelfTest = "emergency cooling started" }
            else if blind { out.abortSelfTest = "sensor data went missing" }
            else if commands.contains(where: { $0.percentValue > SelfTestRun.spinPercent + 10 }) {
                out.abortSelfTest = "the Mac got warm and the fans are needed for cooling"
            } else if let cmds = input.selfTestStep() {
                // Exact commands: no easing, and a release must reach macOS at once.
                out.commands = cmds
                out.note = "self-check running"
                previous = cmds
                return out
            }
        }
        if blind {
            commands = Array(repeating: .system, count: commands.count)
            handover.clearIdle()
            out.blind = true
            out.note = "sensors unavailable, macOS controls the fans"
        } else {
            rampDown.apply(&commands, percentPerSecond: input.timing.rampDownPercentPerSecond, now: now)
            if rampDown.isEasing, out.note == nil { out.note = "easing down" }
        }
        out.commands = commands
        previous = commands
        return out
    }
}
