import Foundation
import Testing
@testable import ThermalCore

// MARK: - Helpers

private func constant(_ t: Double?) -> (SensorSource) -> Double? { { _ in t } }

private let simple = Curve(points: [.init(50, 0), .init(70, 50), .init(90, 100)],
                           smoothingSeconds: 0, hysteresis: 0,
                           rampUpPercentPerSecond: 1000, rampDownPercentPerSecond: 1000)

private func percent(_ c: FanCommand) -> Double? {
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
        let m = mod("build", cooldown: Cooldown(untilBelowCelsius: 60, minSeconds: 0, maxSeconds: 30))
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

// MARK: - Sensors

@Suite struct SensorTests {
    @Test func groupsAndAggregates() {
        let snap = SensorSnapshot([
            SensorReading(id: "smc:Tp01", name: "p", group: "cpu.p", celsius: 60),
            SensorReading(id: "smc:Te05", name: "e", group: "cpu.e", celsius: 40),
            SensorReading(id: "smc:Tg05", name: "g", group: "gpu", celsius: 50),
        ])
        #expect(snap.value(SensorSource(["group:cpu"], aggregate: .max)) == 60)
        #expect(snap.value(SensorSource(["group:cpu"], aggregate: .mean)) == 50)
        #expect(snap.value(.hotspot) == 60)
        #expect(snap.value(SensorSource(["smc:Tg05"])) == 50)
        #expect(snap.value(SensorSource(["group:missing"])) == nil)
    }

    @Test func hottestNamesTheSource() {
        let snap = SensorSnapshot([
            SensorReading(id: "smc:Tpx9", name: "p", group: "cpu.p", celsius: 76),
            SensorReading(id: "smc:Tg05", name: "g", group: "gpu", celsius: 49),
            SensorReading(id: "smc:TB0T", name: "b", group: "battery", celsius: 90),
        ])
        #expect(snap.hottest(.hotspot)?.group == "cpu.p") // battery is not part of the source
    }

    @Test func smootherDampsBursts() {
        var s = Smoother(seconds: 8)
        s.update(50, now: 0)
        let v = s.update(76, now: 3)! // a 3 s single-core burst
        #expect(v > 50 && v < 60)
        #expect(s.update(nil, now: 4) == v) // missing samples keep the value
    }

    @Test func trendNeedsASustainedSlopeAndHasHysteresis() {
        var t = TrendTracker()
        for i in 0...10 { t.update(50, now: Double(i * 3)) }
        #expect(t.trend == .stable)
        var now = 30.0, v = 50.0
        for _ in 0..<10 { now += 3; v += 0.25; t.update(v, now: now) } // 5 °C/min
        #expect(t.trend == .rising)
        for _ in 0..<10 { now += 3; v += 0.1; t.update(v, now: now) } // 2 °C/min: still rising (hysteresis)
        #expect(t.trend == .rising)
        for _ in 0..<12 { now += 3; t.update(v, now: now) } // flat
        #expect(t.trend == .stable)
        for _ in 0..<10 { now += 3; v -= 0.3; t.update(v, now: now) }
        #expect(t.trend == .falling)
    }

    @Test func gatedGroupsStayAndSourceDoesNotFlap() {
        func snap(_ p: Double?, _ e: Double) -> SensorSnapshot {
            var r = [SensorReading(id: "smc:Tex0", name: "e", group: "cpu.e", celsius: e),
                     SensorReading(id: "smc:Tg05", name: "g", group: "gpu", celsius: 40)]
            if let p { r.append(SensorReading(id: "smc:Tpx0", name: "p", group: "cpu.p", celsius: p)) }
            return SensorSnapshot(r)
        }
        var d = DisplayTemperatures()
        for i in 0..<10 { d.update(snap(46, 44), now: Double(i)) }
        #expect(d.hottestGroup == "cpu")
        #expect(abs(d.values["cpu"]! - 45) < 0.1) // P and E combined
        d.update(snap(nil, 44.5), now: 10) // P cluster gates
        #expect(d.values["cpu.p"] != nil)   // still shown
        #expect(!d.active.contains("cpu.p"))
        #expect(d.hottestGroup == "cpu")    // still the CPU, no flip to GPU
        for i in 11..<60 { d.update(snap(nil, 44.5), now: Double(i)) }
        #expect(d.hottestGroup == "cpu")
        #expect(d.trend.trend == .stable)  // gating is not a temperature change
    }

    @Test func typicalIgnoresSingleCoreBurstsButNotPinnedCores() {
        func snap(_ p: [Double]) -> SensorSnapshot {
            SensorSnapshot(p.enumerated().map { SensorReading(id: "smc:Tpx\($0.offset)", name: "p", group: "cpu.p", celsius: $0.element) }
                + [SensorReading(id: "smc:Tg05", name: "g", group: "gpu", celsius: 40)])
        }
        // One cluster bursts to 62 while the others sit at 44: average 47.6, floor 50.
        #expect(snap([62, 44, 44, 44, 44]).value(.typical)! == 50)
        #expect(snap([62, 44, 44, 44, 44]).value(.hotspot)! == 62)
        // All clusters hot: same as max-ish.
        #expect(snap([90, 88, 89, 90, 87]).value(.typical)! == 88.8)
        // One cluster pinned at 98: still counts (86).
        #expect(snap([98, 45, 45, 45, 45]).value(.typical)! == 86)
    }

    @Test func migrationMovesDefaultCurvesButNotSafety() {
        var cfg = ThermalConfig.default
        cfg.version = 1
        for p in cfg.profiles.indices {
            cfg.profiles[p].fans = cfg.profiles[p].fans.map {
                if case .curve(var c) = $0 { c.source = .hotspot; return .curve(c) } else { return $0 }
            }
        }
        let changed = cfg.migrate()
        #expect(changed)
        #expect(cfg.version == ThermalConfig.currentVersion)
        if case .curve(let c) = cfg.profile("balanced")!.fans[0] { #expect(c.source == .typical) } else { Issue.record("no curve") }
        #expect(cfg.safety.source == .hotspot)
        let again = cfg.migrate()
        #expect(!again)
    }

    @Test func holdKeepsGatedSensorsForAWhile() {
        var h = SensorHold(dropSeconds: 60)
        let g = SensorReading(id: "smc:Tg05", name: "g", group: "gpu", celsius: 50)
        _ = h.apply(SensorSnapshot([g]), now: 0)
        let held = h.apply(SensorSnapshot([]), now: 10).readings
        #expect(held.count == 1 && held[0].celsius == 50 && held[0].heldSeconds == 10)
        #expect(h.apply(SensorSnapshot([]), now: 80).readings.isEmpty)
    }

    @Test func idleCoreShowsItsAverageAndSettlesTowardNeighbours() {
        var h = SensorHold()
        func core(_ id: String, _ c: Double) -> SensorReading { SensorReading(id: id, name: id, group: "cpu.e.core", celsius: c) }
        _ = h.apply(SensorSnapshot([core("a", 60), core("b", 45)]), now: 0)
        // Core a sleeps (placeholder 40.0): shows ~60, marked held, not 40 and not "idle".
        let r1 = h.apply(SensorSnapshot([core("a", 40), core("b", 45)]), now: 2).readings.first { $0.id == "a" }!
        #expect(r1.heldSeconds != nil && r1.celsius > 55)
        // A minute later it has settled near its neighbour, never below it.
        var last = r1.celsius
        for t in stride(from: 4.0, through: 120, by: 2) {
            last = h.apply(SensorSnapshot([core("a", 40), core("b", 45)]), now: t).readings.first { $0.id == "a" }!.celsius
        }
        #expect(last < 47 && last >= 45)
    }

    @Test func reactivatedCoreStartsFromItsNewReading() {
        var h = SensorHold()
        func core(_ c: Double) -> SensorReading { SensorReading(id: "a", name: "a", group: "cpu.p.core", celsius: c) }
        for t in stride(from: 0.0, through: 20, by: 2) { _ = h.apply(SensorSnapshot([core(74)]), now: t) }
        for t in stride(from: 22.0, through: 60, by: 2) { _ = h.apply(SensorSnapshot([core(40)]), now: t) } // idle
        _ = h.apply(SensorSnapshot([core(50)]), now: 62) // wakes up cooler
        let held = h.apply(SensorSnapshot([core(40)]), now: 64).readings[0] // and sleeps again
        #expect(abs(held.celsius - 50) < 0.5) // its new average, not a blend with the old 74
    }

    @Test func reactivatedGroupDisplayStartsFresh() {
        var d = DisplayTemperatures()
        func snap(_ p: Double?) -> SensorSnapshot {
            var r = [SensorReading(id: "smc:Tex0", name: "e", group: "cpu.e", celsius: 45)]
            if let p { r.append(SensorReading(id: "smc:Tpx0", name: "p", group: "cpu.p", celsius: p)) }
            return SensorSnapshot(r)
        }
        for t in 0..<20 { d.update(snap(74), now: Double(t)) }
        for t in 20..<30 { d.update(snap(nil), now: Double(t)) } // gated for 10 s
        d.update(snap(52), now: 30)
        #expect(abs(d.values["cpu.p"]! - 52) < 0.01)
    }

    @Test func rampDownEasesButRisesPassThrough() {
        var l = RampDownLimiter()
        var c: [FanCommand] = [.percent(100)]
        l.apply(&c, percentPerSecond: 5, now: 0)
        c = [.percent(0)]; l.apply(&c, percentPerSecond: 5, now: 2)
        #expect(c == [.percent(90)] && l.isEasing)
        c = [.percent(0)]; l.apply(&c, percentPerSecond: 5, now: 20)
        #expect(c == [.percent(0)] && !l.isEasing)
        c = [.percent(100)]; l.apply(&c, percentPerSecond: 5, now: 21)
        #expect(c == [.percent(100)]) // no limit going up
        c = [.system]; l.apply(&c, percentPerSecond: 5, now: 22)
        #expect(c == [.system])
    }

    @Test func cooldownPhaseText() {
        let t: (Double) -> String = { "\(Int($0)) °C" }
        let d: (Double) -> String = { "\(Int($0))s" }
        let m = ActiveModifier(id: "build", name: "Build", phase: "cooling down", remaining: 115, untilBelowCelsius: 60)
        #expect(m.phaseText(temperature: t, duration: d) == "cooling down until < 60 °C or 115s")
        let held = ActiveModifier(id: "build", name: "Build", phase: "cooling down", remaining: 115, untilBelowCelsius: 60, minRemaining: 12)
        #expect(held.phaseText(temperature: t, duration: d) == "cooling down · at least 12s, then until < 60 °C or 115s")
        #expect(ActiveModifier(id: "boost", name: "Boost", phase: "active", remaining: 250).phaseText(temperature: t, duration: d) == "active · 250s left")
    }

    @Test func catalogClassifiesM4ProFamilies() {
        #expect(SensorCatalog.describe(smcKey: "Tpx9")?.group == "cpu.p")
        #expect(SensorCatalog.describe(smcKey: "Tex1")?.group == "cpu.e")
        #expect(SensorCatalog.describe(smcKey: "Tp1i")?.group == "cpu.p.core")
        #expect(SensorCatalog.describe(smcKey: "Te05")?.group == "cpu.e.core")
        #expect(SensorCatalog.describe(smcKey: "Tg1U")?.group == "gpu")
        #expect(SensorCatalog.describe(hidName: "PMU tdev1") == nil)
        #expect(SensorCatalog.describe(hidName: "PMU tdie3")?.group == "die")
    }

    @Test func powerGatedAndUnusedReadingsAreInvalid() {
        #expect(!SensorCatalog.isValid(-4, group: "gpu"))   // gated GPU
        #expect(!SensorCatalog.isValid(3.9, group: "gpu"))
        #expect(SensorCatalog.isValid(36, group: "gpu"))
        #expect(!SensorCatalog.isValid(0, group: "other"))  // unused key
        #expect(SensorCatalog.isValid(5, group: "battery")) // cold battery is real
        #expect(!SensorCatalog.isValid(-9200, group: "other"))
    }
}

// MARK: - Codable

@Suite struct SensorNeedTests {
    @Test func defaultConfigNeedsOnlyAggregatesAndGPU() {
        let need = ThermalConfig.default.sensorNeed
        #expect(need.groups == ["cpu.p", "cpu.e", "gpu"])
        #expect(need.ids.isEmpty)
    }

    @Test func customSourcesAreIncluded() {
        var config = ThermalConfig.default
        config.safety.source = SensorSource(["group:die", "smc:TB0T"])
        let need = config.sensorNeed
        #expect(need.groups.contains("die"))
        #expect(need.ids.contains("smc:TB0T"))
    }
}

@Suite struct SummaryTests {
    private let base = ThermalSummary(hotspot: 50, maxRPM: 0, emergency: false, boosting: false, profileID: "balanced")

    @Test func smallChangesAreNotPushed() {
        var s = base
        s.hotspot = 50.6
        #expect(!s.differsMeaningfully(from: base))
        s.maxRPM = 0.5
        #expect(!s.differsMeaningfully(from: base))
    }

    @Test func meaningfulChangesArePushed() {
        var s = base; s.hotspot = 51.2
        #expect(s.differsMeaningfully(from: base))
        s = base; s.maxRPM = 1350 // fans start
        #expect(s.differsMeaningfully(from: base))
        s = base; s.boosting = true
        #expect(s.differsMeaningfully(from: base))
        #expect(base.differsMeaningfully(from: nil))
    }
}

@Suite struct CodableTests {
    @Test func configRoundTrips() throws {
        let data = try ThermalJSON.encoder().encode(ThermalConfig.default)
        let back = try ThermalJSON.decoder().decode(ThermalConfig.self, from: data)
        #expect(back == .default)
    }

    @Test func fanModeJSONIsReadable() throws {
        let json = String(decoding: try ThermalJSON.encoder().encode(FanMode.fixed(percent: 40)), as: UTF8.self)
        #expect(json == #"{"percent":40,"type":"fixed"}"#)
    }

    @Test func requestRoundTrips() throws {
        let r = ThermalRequest.setModifier(id: "build", on: true, seconds: 60)
        let back = try ThermalJSON.decoder().decode(ThermalRequest.self, from: ThermalJSON.encoder().encode(r))
        guard case .setModifier(let id, let on, let s) = back else { Issue.record("wrong case"); return }
        #expect(id == "build" && on && s == 60)
    }
}
