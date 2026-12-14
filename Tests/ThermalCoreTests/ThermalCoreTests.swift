// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import ThermalCore

// MARK: - Helpers

func constant(_ t: Double?) -> (SensorSource) -> Double? { { _ in t } }

let simple = Curve(points: [.init(50, 0), .init(70, 50), .init(90, 100)],
                   smoothingSeconds: 0, hysteresis: 0,
                   rampUpPercentPerSecond: 1000, rampDownPercentPerSecond: 1000)

func percent(_ c: FanCommand) -> Double? {
    if case .percent(let p) = c { return p }
    return nil
}

// MARK: - Curve

@Suite struct CurveTests {
    @Test func interpolatesAndClamps() {
        #expect(simple.percent(at: 40) == 0)
        #expect(simple.percent(at: 60) == 25)
        #expect(simple.percent(at: 80) == 75)
        #expect(simple.percent(at: 120) == 100)
    }

    @Test func unsortedPointsAreSorted() {
        let c = Curve(points: [.init(90, 100), .init(50, 0)])
        #expect(c.percent(at: 70) == 50)
        #expect(c.startCelsius == 50)
    }

    @Test func rpmMapping() {
        #expect(rpm(forPercent: 0, min: 1350, max: 5777) == 1350)
        #expect(rpm(forPercent: 100, min: 1350, max: 5777) == 5777)
        #expect(rpm(forPercent: 150, min: 1350, max: 5777) == 5777)
    }
}

// MARK: - Controller

@Suite struct ControllerTests {
    @Test func systemModeStaysSystem() {
        var s = FanControlState()
        do { let r = s.step(mode: .system, effect: .init(), fallback: simple, temperature: constant(80), now: 0); #expect(r == .system) }
    }

    @Test func belowStartHandsBackToSystem() {
        var s = FanControlState()
        do { let r = s.step(mode: .curve(simple), effect: .init(), fallback: simple, temperature: constant(45), now: 0); #expect(r == .system) }
    }

    @Test func belowStartMinimumHoldsZeroPercent() {
        var c = simple
        c.below = .minimum
        var s = FanControlState()
        do { let r = s.step(mode: .curve(c), effect: .init(), fallback: simple, temperature: constant(45), now: 0); #expect(r == .percent(0)) }
    }

    @Test func missingSensorFailsSafeToSystem() {
        var s = FanControlState()
        _ = s.step(mode: .curve(simple), effect: .init(), fallback: simple, temperature: constant(80), now: 0)
        do { let r = s.step(mode: .curve(simple), effect: .init(), fallback: simple, temperature: constant(nil), now: 1); #expect(r == .system) }
    }

    @Test func rampLimitsChangeRate() {
        var c = simple
        c.rampUpPercentPerSecond = 10
        c.rampDownPercentPerSecond = 2
        var s = FanControlState()
        // First sample jumps straight to the target (coming from macOS control).
        do { let r = s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(60), now: 0); #expect(percent(r) == 25) }
        // Target 100 %: limited to +10 %/s.
        do { let r = s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(95), now: 1); #expect(percent(r) == 35) }
        do { let r = s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(95), now: 2); #expect(percent(r) == 45) }
        // Falling: limited to −2 %/s.
        do { let r = s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(60), now: 3); #expect(percent(r) == 43) }
    }

    @Test func hysteresisDelaysSlowdown() {
        var c = simple
        c.hysteresis = 3
        var s = FanControlState()
        _ = s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(80), now: 0) // 75 %
        // A 2 °C drop stays inside the deadband: same output.
        do { let r = s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(78), now: 1); #expect(percent(r) == 75) }
        // A 6 °C drop: the effective temperature follows at +3 °C (77 °C → 67.5 %).
        do { let r = s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(74), now: 2); #expect(percent(r) == 67.5) }
        // Rising again applies immediately.
        do { let r = s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(90), now: 3); #expect(percent(r) == 100) }
    }

    @Test func smoothingDampsSpikes() {
        var c = simple
        c.smoothingSeconds = 5
        var s = FanControlState()
        _ = s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(60), now: 0)
        let p = percent(s.step(mode: .curve(c), effect: .init(), fallback: c, temperature: constant(90), now: 1))!
        #expect(p > 25 && p < 50) // well below the unsmoothed 100 %
    }

    @Test func fixedModeAppliesModifiers() {
        var s = FanControlState()
        var e = ModifierEffect()
        e.maxPercent = 30
        do { let r = s.step(mode: .fixed(percent: 80), effect: e, fallback: simple, temperature: constant(nil), now: 0); #expect(r == .percent(30)) }
    }

    @Test func modifiersTakeOverSystemFansWithFallback() {
        var s = FanControlState()
        let e = ModifierEffect.combine([BuiltIn.build])
        // "Apple Auto" + an active build at 45 °C: build's min 25 % applies via the fallback curve.
        do { let r = s.step(mode: .system, effect: e, fallback: simple, temperature: constant(45), now: 0); #expect(r == .percent(25)) }
    }

    @Test func curveOffsetRampsEarlier() {
        var s = FanControlState()
        var e = ModifierEffect()
        e.curveOffset = 10
        // 60 °C + 10 °C offset → evaluated at 70 °C → 50 %.
        do { let r = s.step(mode: .curve(simple), effect: e, fallback: simple, temperature: constant(60), now: 0); #expect(r == .percent(50)) }
    }
}

// MARK: - Modifier stacking

@Suite struct ModifierTests {
    private func mod(_ id: String, min: Double = 0, add: Double = 0, offset: Double = 0, cap: Double? = nil,
                     cooldown: Cooldown = Cooldown(minSeconds: 0, maxSeconds: 0)) -> Modifier {
        Modifier(id: id, name: id, minPercent: min, addPercent: add, curveOffset: offset, maxPercent: cap, cooldown: cooldown)
    }

    @Test func stackingRules() {
        let e = ModifierEffect.combine([
            mod("docker", min: 20, offset: 5),
            mod("rust", min: 30, add: 10, offset: 8),
            mod("call", cap: 40),
        ])
        #expect(e.curveOffset == 13)  // offsets sum
        #expect(e.addPercent == 10)
        #expect(e.minPercent == 30)   // highest minimum
        #expect(e.maxPercent == 40)   // lowest cap
        #expect(e.apply(to: 50) == 40)
        #expect(e.apply(to: 0) == 30)
    }

    @Test func stackingIsCapped() {
        let many = (0..<10).map { mod("m\($0)", add: 20, offset: 10) }
        let e = ModifierEffect.combine(many)
        #expect(e.curveOffset == ModifierEffect.maxTotalOffset)
        #expect(e.addPercent == ModifierEffect.maxTotalAdd)
    }

    @Test func cooldownEndsAtTemperatureTarget() {
        let m = mod("build", min: 25, cooldown: Cooldown(untilBelowCelsius: 60, minSeconds: 5, maxSeconds: 100))
        var t = ModifierTracker()
        _ = t.update(triggered: ["build"], modifiers: [m], temperature: constant(80), now: 0)
        // Trigger gone, still hot: cooling down.
        var e = t.update(triggered: [], modifiers: [m], temperature: constant(80), now: 1)
        #expect(e.first?.phase == .coolingDown(since: 1))
        // Cool, but inside minSeconds: still held.
        e = t.update(triggered: [], modifiers: [m], temperature: constant(50), now: 3)
        #expect(e.count == 1)
        // Cool and past minSeconds: done.
        e = t.update(triggered: [], modifiers: [m], temperature: constant(50), now: 7)
        #expect(e.isEmpty)
    }

    @Test func cooldownEndsAtTimeout() {
        let m = mod("build", min: 30, cooldown: Cooldown(untilBelowCelsius: 60, minSeconds: 0, maxSeconds: 30))
        var t = ModifierTracker()
        _ = t.update(triggered: ["build"], modifiers: [m], temperature: constant(90), now: 0)
        do { let r = t.update(triggered: [], modifiers: [m], temperature: constant(90), now: 10); #expect(r.count == 1) }
        do { let r = t.update(triggered: [], modifiers: [m], temperature: constant(90), now: 41); #expect(r.isEmpty) }
    }

    @Test func retriggerDuringCooldownReactivates() {
        let m = mod("build", cooldown: Cooldown(minSeconds: 0, maxSeconds: 60))
        var t = ModifierTracker()
        _ = t.update(triggered: ["build"], modifiers: [m], temperature: constant(70), now: 0)
        _ = t.update(triggered: [], modifiers: [m], temperature: constant(70), now: 5)
        let e = t.update(triggered: ["build"], modifiers: [m], temperature: constant(70), now: 8)
        #expect(e.first?.phase == .active(since: 8))
    }

    @Test func zeroCooldownEndsImmediately() {
        var t = ModifierTracker()
        _ = t.update(triggered: ["boost"], modifiers: [BuiltIn.boost], temperature: constant(50), now: 0)
        do { let r = t.update(triggered: [], modifiers: [BuiltIn.boost], temperature: constant(50), now: 1); #expect(r.isEmpty) }
    }
}

// MARK: - Safety

@Suite struct SafetyTests {
    @Test func emergencyLatchesWithHysteresis() {
        var g = EmergencyGuard()
        let s = Safety(triggerCelsius: 100, releaseCelsius: 90)
        do { let r = g.update(temperature: 99, safety: s); #expect(!r) }
        do { let r = g.update(temperature: 100, safety: s); #expect(r) }
        do { let r = g.update(temperature: 95, safety: s); #expect(r) } // still latched
        do { let r = g.update(temperature: nil, safety: s); #expect(r) } // a missing reading does not clear it
        do { let r = g.update(temperature: 89, safety: s); #expect(!r) }
    }
}

@Suite struct CapReleaseTests {
    @Test func capOnlyModifierEndsImmediately() {
        var t = ModifierTracker()
        var quiet = BuiltIn.call
        quiet.cooldown = Cooldown(minSeconds: 30, maxSeconds: 120) // even with a cooldown configured
        _ = t.update(triggered: ["call"], modifiers: [quiet], temperature: { _ in 50 }, now: 0)
        let after = t.update(triggered: [], modifiers: [quiet], temperature: { _ in 50 }, now: 1)
        #expect(after.isEmpty)
    }

    @Test func coolingDownModifierKeepsBoostButDropsCap() {
        var mixed = BuiltIn.build
        mixed.maxPercent = 40
        var t = ModifierTracker()
        let on = t.update(triggered: ["build"], modifiers: [mixed], temperature: { _ in 80 }, now: 0)
        #expect(ModifierEffect.combine(on).maxPercent == 40)
        let cooling = t.update(triggered: [], modifiers: [mixed], temperature: { _ in 80 }, now: 1)
        let e = ModifierEffect.combine(cooling)
        #expect(e.maxPercent == nil)
        #expect(e.minPercent == mixed.minPercent)
    }
}

@Suite struct EffectiveCurveTests {
    @Test func buildModifierShiftsAndFloorsTheCurve() {
        let c = BuiltIn.balancedCurve // 60/0, 70/25, 85/65, 95/100, below macOS
        let none = ModifierEffect()
        #expect(none.effectivePercent(c, at: 50) == nil)   // macOS below the start
        #expect(none.effectivePercent(c, at: 70) == 25)
        let build = ModifierEffect.combine([BuiltIn.build]) // +8 °C earlier, at least 25 %
        #expect(build.effectivePercent(c, at: 50) == 25)    // taken over at the floor
        #expect(build.effectivePercent(c, at: 70)! > 25)    // behaves like 78 °C
        #expect(abs(build.effectivePercent(c, at: 70)! - c.percent(at: 78)) < 0.001)
        let call = ModifierEffect.combine([BuiltIn.call])   // cap 30 %
        #expect(call.effectivePercent(c, at: 95) == 30)
    }
}
