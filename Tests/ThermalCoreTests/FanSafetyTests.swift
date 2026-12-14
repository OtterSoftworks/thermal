// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import ThermalCore

@Suite struct HandoverTests {
    let timing = Timing(engageDelaySeconds: 10, releaseGraceSeconds: 60, rampDownPercentPerSecond: 5)
    let fans = 2

    private func situation(controlling: Bool, urgent: Bool = false, emergency: Bool = false,
                           fallback: Double? = nil) -> HandoverDelays.Situation {
        .init(controlling: controlling, urgent: urgent, emergency: emergency,
              fallback: fallback.map { [FanCommand](repeating: .percent($0), count: fans) })
    }

    @Test func engageDelayKeepsFansWithMacOSAtFirst() {
        var h = HandoverDelays()
        var c: [FanCommand] = [.percent(40), .percent(40)]
        #expect(h.apply(&c, situation(controlling: false), timing: timing, now: 0) != nil)
        #expect(c == [.system, .system])
        c = [.percent(40), .percent(40)]
        _ = h.apply(&c, situation(controlling: false), timing: timing, now: 10)
        #expect(c == [.percent(40), .percent(40)]) // delay over
    }

    @Test func urgentSkipsTheEngageDelay() {
        var h = HandoverDelays()
        var c: [FanCommand] = [.percent(100), .percent(100)]
        _ = h.apply(&c, situation(controlling: false, urgent: true), timing: timing, now: 0)
        #expect(c == [.percent(100), .percent(100)])
    }

    @Test func coolReleaseWaitsTheGraceAtMinimum() {
        var h = HandoverDelays()
        var c: [FanCommand] = [.system, .system]
        _ = h.apply(&c, situation(controlling: true, fallback: 0), timing: timing, now: 0)
        #expect(c == [.percent(0), .percent(0)])
        c = [.system, .system]
        _ = h.apply(&c, situation(controlling: true, fallback: 0), timing: timing, now: 60)
        #expect(c == [.system, .system]) // grace over: back to macOS
    }

    @Test func noGraceWhileStillWarm() {
        // Boost ended at 95 °C on Apple Auto: the fallback curve still wants 70 %.
        var h = HandoverDelays()
        var c: [FanCommand] = [.system, .system]
        let note = h.apply(&c, situation(controlling: true, fallback: 70), timing: timing, now: 0)
        #expect(c == [.percent(70), .percent(70)])
        #expect(note?.contains("warm") == true)
        // Even long after, it keeps cooling while warm; the grace never started.
        c = [.system, .system]
        _ = h.apply(&c, situation(controlling: true, fallback: 70), timing: timing, now: 600)
        #expect(c == [.percent(70), .percent(70)])
        #expect(h.idleSince == nil)
        // Cool now: the grace starts from here, not from when control ended.
        c = [.system, .system]
        _ = h.apply(&c, situation(controlling: true, fallback: 0), timing: timing, now: 610)
        #expect(c == [.percent(0), .percent(0)])
        #expect(h.idleSince == 610)
    }

    @Test func emergencyResetsBothDelays() {
        var h = HandoverDelays()
        var c: [FanCommand] = [.system, .system]
        _ = h.apply(&c, situation(controlling: true, fallback: 0), timing: timing, now: 0)
        #expect(h.idleSince == 0)
        c = [.percent(100), .percent(100)]
        _ = h.apply(&c, situation(controlling: true, emergency: true), timing: timing, now: 5)
        #expect(h.idleSince == nil && h.wantSince == nil)
        #expect(c == [.percent(100), .percent(100)])
    }

    @Test func notControllingMeansNothingToHandBack() {
        var h = HandoverDelays()
        var c: [FanCommand] = [.system, .system]
        #expect(h.apply(&c, situation(controlling: false), timing: timing, now: 0) == nil)
        #expect(c == [.system, .system])
    }
}

@Suite struct CapTests {
    let safety = Safety(triggerCelsius: 100, releaseCelsius: 90)

    private var call: ModifierEffect { ModifierEffect.combine([BuiltIn.call]) } // cap 30 %

    @Test func capHoldsWellBelowTheTrigger() {
        #expect(call.liftingCap(at: 80, safety: safety).maxPercent == 30)
        #expect(call.liftingCap(at: 90, safety: safety).maxPercent == 30)
        #expect(call.liftingCap(at: nil, safety: safety).maxPercent == 30)
    }

    @Test func capRisesNearTheTriggerAndIsGoneJustBelowIt() {
        let mid = call.liftingCap(at: 94, safety: safety).maxPercent ?? 0
        #expect(mid > 30 && mid < 100)
        #expect(call.liftingCap(at: 98, safety: safety).maxPercent == nil)
        #expect(call.liftingCap(at: 99.5, safety: safety).maxPercent == nil)
    }

    @Test func capRisesMonotonically() {
        var last = 0.0
        for t in stride(from: 85.0, through: 98.0, by: 0.5) {
            let cap = call.liftingCap(at: t, safety: safety).maxPercent ?? 100
            #expect(cap >= last)
            last = cap
        }
    }

    @Test func boostBeatsACap() {
        let e = ModifierEffect.combine([BuiltIn.boost, BuiltIn.call])
        #expect(e.apply(to: 20) == 100)
    }

    @Test func capBelowTheFloorIsRaisedByValidation() throws {
        var config = ThermalConfig.default
        var m = BuiltIn.call
        m.maxPercent = 0
        config.modifiers = [m]
        #expect(try config.validated().modifiers.first?.maxPercent == ModifierEffect.minimumCap)
    }
}
