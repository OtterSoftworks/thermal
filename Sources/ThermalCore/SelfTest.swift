// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Result of a fan control self-check (`fanctl doctor`, or automatically after a macOS update).
public struct SelfTestReport: Codable, Equatable, Sendable {
    public struct Step: Codable, Equatable, Sendable {
        public var name: String
        public var ok: Bool
        public var detail: String

        public init(_ name: String, ok: Bool, _ detail: String) {
            self.name = name
            self.ok = ok
            self.detail = detail
        }
    }

    public var started: Date
    public var finished: Date?
    /// macOS version and build the check ran on (a new one triggers an automatic check).
    public var os: String
    public var automatic: Bool
    public var steps: [Step]

    public init(started: Date, os: String, automatic: Bool, steps: [Step] = []) {
        self.started = started
        self.os = os
        self.automatic = automatic
        self.steps = steps
    }

    public var running: Bool { finished == nil }
    /// nil while running.
    public var passed: Bool? { running ? nil : steps.allSatisfy(\.ok) }
    public var firstFailure: Step? { steps.first { !$0.ok } }
}

/// The live part of the self-check, as a pure state machine the daemon steps every tick:
/// 1. spin: unlock and hold every fan at 50 % until each turns clearly faster than its minimum;
/// 2. release: hand every fan back to macOS and confirm it took them (mode not manual, Ftst 0).
/// Emergency cooling and missing sensors take precedence (the daemon aborts the run).
public struct SelfTestRun: Sendable {
    public struct Observation: Sendable {
        public var now: Double
        public var rpm: [Double]
        public var minRPM: [Double]
        public var maxRPM: [Double]
        /// Fan is in manual mode (ours).
        public var manual: [Bool]
        public var ftstSet: Bool
        /// The driver gave up unlocking (backing off).
        public var unlockBlocked: Bool

        public init(now: Double, rpm: [Double], minRPM: [Double], maxRPM: [Double], manual: [Bool],
                    ftstSet: Bool, unlockBlocked: Bool) {
            self.now = now
            self.rpm = rpm
            self.minRPM = minRPM
            self.maxRPM = maxRPM
            self.manual = manual
            self.ftstSet = ftstSet
            self.unlockBlocked = unlockBlocked
        }
    }

    public static let spinPercent = 50.0
    /// Unlocking takes ~8 s and spinning up a few more.
    public static let spinTimeout = 40.0
    public static let releaseTimeout = 15.0

    private enum Phase: Sendable { case spin(since: Double), release(since: Double), done }
    private var phase: Phase?
    public private(set) var steps: [SelfTestReport.Step] = []

    public init() {}

    public var finished: Bool { if case .done = phase { return true } else { return false } }

    /// Commands for this tick, or nil once finished (then read `steps`).
    public mutating func step(_ o: Observation) -> [FanCommand]? {
        let n = o.rpm.count
        let spin = [FanCommand](repeating: .percent(Self.spinPercent), count: n)
        let release = [FanCommand](repeating: .system, count: n)
        switch phase {
        case nil:
            phase = .spin(since: o.now)
            return spin
        case .spin(let since)?:
            let elapsed = o.now - since
            // Clearly above minimum: 40 % of the range (the target is 50 %).
            let fast = (0..<n).allSatisfy { i in o.rpm[i] >= o.minRPM[i] + 0.4 * (o.maxRPM[i] - o.minRPM[i]) }
            if o.unlockBlocked {
                steps.append(.init("Take control", ok: false,
                                   "the unlock (Ftst) was refused; macOS may have changed how fans are handed over"))
                phase = .release(since: o.now)
                return release
            }
            if fast && o.manual.allSatisfy({ $0 }) {
                let rpms = o.rpm.map { String(Int($0)) }.joined(separator: ", ")
                steps.append(.init("Take control", ok: true, String(format: "fans at %@ rpm after %.0f s", rpms, elapsed)))
                phase = .release(since: o.now)
                return release
            }
            if elapsed >= Self.spinTimeout {
                let manual = o.manual.allSatisfy { $0 }
                steps.append(.init("Take control", ok: false, manual
                        ? "fans are in manual mode but did not speed up (\(o.rpm.map { String(Int($0)) }.joined(separator: ", ")) rpm)"
                        : "fans did not enter manual mode within \(Int(Self.spinTimeout)) s"))
                phase = .release(since: o.now)
                return release
            }
            return spin
        case .release(let since)?:
            let back = !o.ftstSet && !o.manual.contains(true)
            if back {
                steps.append(.init("Hand back to macOS", ok: true, String(format: "macOS has the fans again after %.0f s", o.now - since)))
                phase = .done
                return nil
            }
            if o.now - since >= Self.releaseTimeout {
                steps.append(.init("Hand back to macOS", ok: false,
                                   o.ftstSet ? "Ftst is still set; run `sudo fanctl diag auto`"
                                       : "a fan is still in manual mode; run `sudo fanctl diag auto`"))
                phase = .done
                return nil
            }
            return release
        case .done?:
            return nil
        }
    }

    /// Ends the run early (emergency, sensors lost, sleep).
    public mutating func abort(_ why: String) {
        guard !finished else { return }
        steps.append(.init("Interrupted", ok: false, why))
        phase = .done
    }
}
