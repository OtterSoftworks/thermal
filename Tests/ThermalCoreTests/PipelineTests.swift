// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import ThermalCore

/// The daemon's final stages (CommandPipeline): sensor gaps, handover, emergency, self-check.
@Suite struct CommandPipelineTests {
    let timing = Timing(engageDelaySeconds: 5, releaseGraceSeconds: 60, rampDownPercentPerSecond: 5)

    private func run(_ p: inout CommandPipeline, _ curve: [FanCommand], at now: Double, controlling: Bool = true,
                     missing: Bool = false, emergency: Bool = false, urgent: Bool = false,
                     fallback: [FanCommand] = [.percent(0), .percent(0)],
                     selfTest: (() -> [FanCommand]?)? = nil) -> CommandPipeline.Output {
        var input = CommandPipeline.Input(curve: curve, safetyMissing: missing, emergency: emergency, urgent: urgent,
                                          controlling: controlling, timing: timing, now: now, fallback: { fallback })
        if let selfTest {
            input.selfTestRunning = true
            input.selfTestStep = selfTest
        }
        return p.run(input)
    }

    @Test func engageDelay() {
        var p = CommandPipeline(fanCount: 2)
        let first = run(&p, [.percent(40), .percent(40)], at: 0, controlling: false)
        #expect(first.commands == [.system, .system])
        #expect(first.note?.hasPrefix("warming") == true)
        #expect(run(&p, [.percent(40), .percent(40)], at: 6, controlling: false).commands == [.percent(40), .percent(40)])
    }

    @Test func releaseGraceWaitsWhileHotThenHandsBack() {
        var p = CommandPipeline(fanCount: 2)
        // Curve wants macOS back, but the fallback curve still asks for cooling.
        let warm = run(&p, [.system, .system], at: 0, fallback: [.percent(35), .percent(35)])
        #expect(warm.commands == [.percent(35), .percent(35)])
        #expect(warm.note?.hasPrefix("still warm") == true)
        // Cool: the grace runs at (eased-down) minimum, then macOS gets the fans.
        let cool = run(&p, [.system, .system], at: 1)
        #expect(cool.commands.allSatisfy { $0 != .system })
        #expect(cool.note?.hasPrefix("cool, back to macOS") == true)
        #expect(run(&p, [.system, .system], at: 62).commands == [.system, .system])
    }

    @Test func emergencyDuringTheGraceRestartsIt() {
        var p = CommandPipeline(fanCount: 2)
        _ = run(&p, [.system, .system], at: 0)
        _ = run(&p, [.system, .system], at: 50) // 10 s of grace left
        #expect(run(&p, [.system, .system], at: 51, emergency: true).commands == [.percent(100), .percent(100)])
        let after = run(&p, [.system, .system], at: 52)
        #expect(after.note == "cool, back to macOS in 60 s") // fresh grace, not the old one
        #expect(after.commands.allSatisfy { $0.percentValue > 90 }) // easing down from 100 %
    }

    @Test func emergencySkipsTheEngageDelay() {
        var p = CommandPipeline(fanCount: 2)
        let out = run(&p, [.system, .system], at: 0, controlling: false, emergency: true)
        #expect(out.commands == [.percent(100), .percent(100)])
    }

    @Test func briefGapHoldsThenGoesBlind() {
        var p = CommandPipeline(fanCount: 2)
        _ = run(&p, [.percent(60), .percent(60)], at: 0)
        let gap = run(&p, [.system, .system], at: 1, missing: true)
        #expect(gap.commands == [.percent(60), .percent(60)])
        #expect(gap.note == "sensor data missing, holding")
        #expect(!gap.blind)
        let blind = run(&p, [.system, .system], at: 6.5, missing: true)
        #expect(blind.blind)
        #expect(blind.commands == [.system, .system])
        // Readings return: the gap timer starts over.
        _ = run(&p, [.percent(60), .percent(60)], at: 7)
        #expect(p.noDataSince == nil)
        #expect(!run(&p, [.system, .system], at: 8, missing: true).blind)
    }

    /// The emergency guard keeps its state while the sensor is unreadable: full speed through a
    /// brief gap; after 5 s without data macOS (with its own thermal management) takes over.
    @Test func missingSensorsDuringAnEmergency() {
        var p = CommandPipeline(fanCount: 2)
        _ = run(&p, [.percent(100), .percent(100)], at: 0, emergency: true)
        #expect(run(&p, [.system, .system], at: 2, missing: true, emergency: true).commands == [.percent(100), .percent(100)])
        let blind = run(&p, [.system, .system], at: 7.5, missing: true, emergency: true) // 5 s after the gap began
        #expect(blind.blind && blind.commands == [.system, .system])
    }

    @Test func mixedFallbackWhileHandingBack() {
        var p = CommandPipeline(fanCount: 2)
        let out = run(&p, [.system, .system], at: 0, fallback: [.percent(30), .percent(0)])
        #expect(out.commands == [.percent(30), .percent(0)])
    }

    @Test func selfTestDrivesTheFansExactly() {
        var p = CommandPipeline(fanCount: 2)
        _ = run(&p, [.percent(100), .percent(100)], at: 0)
        let out = run(&p, [.system, .system], at: 1, selfTest: { [.percent(50), .system] })
        #expect(out.commands == [.percent(50), .system]) // no easing, no grace
        #expect(out.note == "self-check running")
        #expect(out.abortSelfTest == nil)
    }

    @Test func emergencyAndMissingSensorsAbortTheSelfTest() {
        var p = CommandPipeline(fanCount: 2)
        var stepped = false
        let em = run(&p, [.system, .system], at: 0, emergency: true, selfTest: { stepped = true; return [.system, .system] })
        #expect(em.abortSelfTest == "emergency cooling started")
        #expect(em.commands == [.percent(100), .percent(100)])
        #expect(!stepped)

        var q = CommandPipeline(fanCount: 2)
        _ = run(&q, [.system, .system], at: 0, missing: true)
        let blind = run(&q, [.system, .system], at: 6, missing: true, selfTest: { [.percent(50), .percent(50)] })
        #expect(blind.abortSelfTest == "sensor data went missing")
        #expect(blind.commands == [.system, .system])
    }

    @Test func warmMacAbortsTheSelfTest() {
        var p = CommandPipeline(fanCount: 2)
        let out = run(&p, [.percent(80), .percent(80)], at: 0, selfTest: { [.percent(50), .percent(50)] })
        #expect(out.abortSelfTest?.contains("fans are needed") == true)
        #expect(out.commands == [.percent(80), .percent(80)])
    }

    /// After sleep the pipeline starts fresh: no engage delay "already served" before the sleep,
    /// no held commands from an hour ago.
    @Test func wakeStartsWithFreshTimers() {
        var p = CommandPipeline(fanCount: 2)
        _ = run(&p, [.percent(40), .percent(40)], at: 0, controlling: false) // engage delay starts
        _ = run(&p, [.percent(70), .percent(70)], at: 6, controlling: false)
        p.reset() // willSleep
        #expect(p.previous == [.system, .system])
        #expect(p.handover.wantSince == nil)
        let wake = run(&p, [.percent(40), .percent(40)], at: 3600, controlling: false)
        #expect(wake.commands == [.system, .system]) // the delay runs again
        let gap = run(&p, [.system, .system], at: 3601, controlling: false, missing: true)
        #expect(gap.commands == [.system, .system]) // nothing stale to hold
    }
}

/// A capped modifier (quiet during a call) under a load the cap can't cool: the cap lifts as
/// the temperature nears the trigger, so the fans settle instead of cycling through emergencies.
@Suite struct CapEmergencySimulationTests {
    /// Crude thermal model: the temperature approaches an equilibrium that falls with fan speed
    /// (102.5 °C at 30 %, 85 °C at 100 %).
    private func simulate(lift: Bool) -> (emergencies: Int, peak: Double) {
        let safety = Safety()
        var cap = ModifierEffect()
        cap.maxPercent = 30
        let curve = Curve(points: [CurvePoint(60, 0), CurvePoint(75, 40), CurvePoint(90, 100)])
        var guardE = EmergencyGuard()
        var t = 80.0, emergencies = 0, was = false, peak = 0.0
        for _ in 0..<3600 {
            let effect = lift ? cap.liftingCap(at: t, safety: safety) : cap
            let em = guardE.update(temperature: t, safety: safety)
            if em && !was { emergencies += 1 }
            was = em
            let pct = em ? 100 : effect.effectivePercent(curve, at: t) ?? 0
            t += 0.02 * ((110 - 0.25 * pct) - t)
            peak = max(peak, t)
        }
        return (emergencies, peak)
    }

    @Test func liftingCapSettlesBelowTheTrigger() {
        let r = simulate(lift: true)
        #expect(r.emergencies == 0)
        #expect(r.peak < Safety().triggerCelsius)
    }

    @Test func aFixedCapWouldCycle() {
        #expect(simulate(lift: false).emergencies > 1)
    }
}
