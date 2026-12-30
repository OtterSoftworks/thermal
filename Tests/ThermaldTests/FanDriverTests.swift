// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SMCKit
import Testing
import ThermalCore
@testable import thermald

/// An SMC with two fans that behaves like the M4 Pro measurements in docs/DESIGN.md §2:
/// manual mode (`F{n}Md=1`) is refused until `Ftst=1` has been set for `unlockDelay` seconds.
final class FakeSMC: FanSMC {
    struct Refused: Error {}

    var keys: [String: Double] = [
        "FNum": 2, "Ftst": 0,
        "F0Mn": 1350, "F0Mx": 5777, "F0Md": 3, "F0Tg": 0, "F0Ac": 0,
        "F1Mn": 1350, "F1Mx": 5777, "F1Md": 3, "F1Tg": 0, "F1Ac": 0,
    ]
    var now = 0.0
    /// Seconds after Ftst=1 before manual mode is accepted; nil: never.
    var unlockDelay: Double? = 8
    var failTargetWrites = false
    private(set) var ftstSetAt: Double?
    private(set) var writes: [(key: String, value: Double)] = []
    private(set) var guarded: [String] = []

    func exists(_ key: String) -> Bool { keys[key] != nil }

    func readDouble(_ key: String) throws -> Double {
        guard let v = keys[key] else { throw Refused() }
        return v
    }

    func write(_ key: String, value: Double) throws {
        guard keys[key] != nil else { throw Refused() }
        if key.hasSuffix("Md"), value == 1 {
            guard let delay = unlockDelay, let at = ftstSetAt, now - at >= delay else { throw Refused() }
        }
        if key.hasSuffix("Tg"), failTargetWrites { throw Refused() }
        if key == "Ftst" { ftstSetAt = value == 1 ? (ftstSetAt ?? now) : nil }
        keys[key] = value
        writes.append((key, value))
    }

    func zero(_ key: String) { try? write(key, value: 0) }
    func installCrashGuard(zeroing keys: [String]) { guarded = keys }

    /// thermalmonitord takes a fan back (e.g. after sleep).
    func reclaim(_ fan: Int) { keys["F\(fan)Md"] = 3 }
    func clearLog() { writes.removeAll() }
    func wrote(_ key: String) -> [Double] { writes.filter { $0.key == key }.map(\.value) }
}

@MainActor
@Suite struct FanDriverTests {
    let smc = FakeSMC()

    private func driver() throws -> FanDriver {
        try FanDriver(smc: smc, clock: { [smc] in smc.now })
    }

    private func hold(_ d: FanDriver, percent: Double = 50) {
        _ = d.apply([.percent(percent), .percent(percent)])
        smc.now += 9
        _ = d.apply([.percent(percent), .percent(percent)])
    }

    @Test func startHandsTheFansBackAndGuardsTheKeys() throws {
        smc.keys["F0Md"] = 1 // left over from a killed run
        smc.keys["Ftst"] = 1
        let d = try driver()
        #expect(d.count == 2)
        #expect(smc.keys["F0Md"] == 0 && smc.keys["Ftst"] == 0)
        #expect(smc.guarded == ["F0Md", "F1Md", "Ftst"])
    }

    @Test func implausibleLimitsFailTheStart() {
        smc.keys["F1Mn"] = 0
        #expect(throws: DriverError.self) { try driver() }
    }

    @Test func noFanCountMeansNoFans() throws {
        smc.keys["FNum"] = nil
        #expect(try driver().limits.isEmpty)
    }

    @Test func unlockTakesFtstThenManualMode() throws {
        let d = try driver()
        #expect(d.apply([.percent(50), .percent(50)])) // pending
        #expect(smc.keys["Ftst"] == 1)
        #expect(d.isUnlocking)
        smc.now += 3
        #expect(d.apply([.percent(50), .percent(50)])) // still refused
        #expect(d.held.isEmpty)
        smc.now += 6
        #expect(!d.apply([.percent(50), .percent(50)]))
        #expect(d.held == [0, 1])
        #expect(!d.isUnlocking)
        let target = rpm(forPercent: 50, min: 1350, max: 5777)
        #expect(smc.keys["F0Tg"] == target && smc.keys["F1Tg"] == target)
        #expect(smc.wrote("Ftst") == [0, 1]) // the start's zero, then one unlock: no re-toggling
    }

    @Test func unlockTimeoutRetriesOnceThenBacksOff() throws {
        smc.unlockDelay = nil // something keeps refusing manual mode
        let d = try driver()
        _ = d.apply([.percent(50), .percent(50)])
        smc.now = 31
        _ = d.apply([.percent(50), .percent(50)]) // first timeout: Ftst reset, retry
        #expect(smc.keys["Ftst"] == 0)
        #expect(!d.unlockBlocked)
        smc.now = 31.5
        _ = d.apply([.percent(50), .percent(50)])
        #expect(smc.keys["Ftst"] == 0) // the reset lasts a second, not microseconds
        smc.now = 32.5
        _ = d.apply([.percent(50), .percent(50)]) // new attempt
        #expect(smc.keys["Ftst"] == 1)
        smc.now = 63
        _ = d.apply([.percent(50), .percent(50)]) // second timeout: back off
        #expect(d.unlockBlocked)
        #expect(smc.keys["Ftst"] == 0 && d.held.isEmpty)

        smc.clearLog()
        smc.now = 63 + 179
        #expect(!d.apply([.percent(50), .percent(50)]))
        #expect(smc.writes.isEmpty) // leaves macOS alone during the back-off
        smc.now = 63 + 181
        _ = d.apply([.percent(50), .percent(50)])
        #expect(smc.wrote("Ftst") == [1]) // tries again afterwards
    }

    @Test func reacquiresAFanMacOSTookBack() throws {
        let d = try driver()
        hold(d)
        smc.reclaim(1)
        smc.clearLog()
        _ = d.apply([.percent(60), .percent(60)])
        #expect(d.held == [0, 1])
        #expect(smc.keys["F1Md"] == 1)
        #expect(smc.keys["F1Tg"] == rpm(forPercent: 60, min: 1350, max: 5777))
    }

    @Test func repeatedTargetWriteFailuresGiveTheFansBack() throws {
        let d = try driver()
        hold(d)
        smc.failTargetWrites = true
        for p in stride(from: 51.0, through: 55, by: 1) { _ = d.apply([.percent(p), .percent(p)]) }
        #expect(d.unlockBlocked)
        #expect(d.held.isEmpty)
        #expect(smc.keys["F0Md"] == 0 && smc.keys["F1Md"] == 0 && smc.keys["Ftst"] == 0)
    }

    @Test func targetsNeverGoBelowTheMinimum() throws {
        let d = try driver()
        hold(d, percent: 0)
        #expect(smc.keys["F0Tg"] == 1350 && smc.keys["F1Tg"] == 1350) // Tg=0 would lock a manual fan
    }

    @Test func releasingWritesModeThenTargetThenFtst() throws {
        let d = try driver()
        hold(d)
        smc.clearLog()
        _ = d.apply([.system, .system])
        #expect(smc.writes.map(\.key) == ["F0Md", "F0Tg", "F1Md", "F1Tg", "Ftst"])
        #expect(smc.writes.allSatisfy { $0.value == 0 })
        #expect(d.held.isEmpty)
    }

    @Test func oneFanBackToMacOSKeepsItsTarget() throws {
        let d = try driver()
        hold(d)
        smc.clearLog()
        _ = d.apply([.percent(50), .system])
        #expect(smc.keys["F1Md"] == 0)
        #expect(smc.wrote("F1Tg").isEmpty) // no Tg=0 while Ftst stays set: it would lock the fan
        #expect(smc.keys["Ftst"] == 1)
        #expect(d.held == [0])
    }

    @Test func anotherWriterIsNoticed() throws {
        let d = try driver()
        hold(d)
        for _ in 0..<3 {
            smc.keys["F0Tg"] = 4000 // another fan tool
            smc.now += 1
            _ = d.apply([.percent(50), .percent(50)])
        }
        #expect(d.overwrittenRecently)
    }

    @Test func ownPreviousTargetReadBackIsNotAnotherWriter() throws {
        let d = try driver()
        hold(d)
        for step in 1...6 {
            let previous = smc.keys["F0Tg"]
            _ = d.apply([.percent(50 + Double(step) * 5), .percent(50)])
            #expect(smc.keys["F0Tg"] != previous)
            smc.keys["F0Tg"] = previous // the SMC still returns the target before this write
            smc.now += 0.1
        }
        #expect(!d.overwrittenRecently)
    }

    @Test func oldOwnTargetWrittenBackLaterIsAnotherWriter() throws {
        let d = try driver()
        hold(d)
        _ = d.apply([.percent(50), .percent(50)])
        let old = smc.keys["F0Tg"]
        _ = d.apply([.percent(80), .percent(50)])
        smc.now += 10
        for _ in 0..<3 {
            smc.keys["F0Tg"] = old // too late to be read-back lag
            smc.now += 1
            _ = d.apply([.percent(80), .percent(50)])
        }
        #expect(d.overwrittenRecently)
    }
}
