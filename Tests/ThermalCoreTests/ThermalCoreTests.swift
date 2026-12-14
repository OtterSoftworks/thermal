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

@Suite struct WorkloadTests {
    /// A process tree sample: cargo with `n` rustc children each using `pct` % of a core.
    private func cargo(rustc n: Int, pct: Double, at t: Double, base: [Int32: UInt64] = [:]) -> [ProcessSample] {
        var s = [ProcessSample(pid: 100, ppid: 50, start: 1, cpuNanos: UInt64(t * 0.05 * 1e9), name: "cargo"),
                 ProcessSample(pid: 50, ppid: 1, start: 1, cpuNanos: 0, name: "zsh")]
        for i in 0..<n {
            s.append(ProcessSample(pid: Int32(200 + i), ppid: 100, start: 1, cpuNanos: UInt64(t * pct / 100 * 1e9), name: "rustc"))
        }
        return s
    }

    @Test func detectsBuildTreeAfterSustainAndReleasesAfterGap() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        for t in stride(from: 0.0, through: 4, by: 2) { d.update(cargo(rustc: 8, pct: 100, at: t), rules: rules, now: t) }
        #expect(d.matches["rust"]?.active == true)
        #expect(d.activeModifiers.contains("build"))
        #expect(d.matches["rust"]?.processes == "rustc ×8, cargo")
        #expect(abs((d.matches["rust"]?.cpuPercent ?? 0) - 805) < 1)
        #expect(d.matches["generic"] == nil) // claimed by the Rust rule, not double-counted
        // Build ends (processes gone): stays on for releaseSeconds, then off.
        d.update([], rules: rules, now: 6)
        #expect(d.activeModifiers.contains("build"))
        #expect(d.matches["rust"]?.processes == "rustc ×8, cargo (stopped)")
        d.update([], rules: rules, now: 17)
        #expect(!d.activeModifiers.contains("build"))
    }

    @Test func shortBlipDoesNotTrigger() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        d.update(cargo(rustc: 8, pct: 100, at: 0), rules: rules, now: 0)
        d.update(cargo(rustc: 8, pct: 100, at: 2), rules: rules, now: 2) // over threshold for 0 s so far
        d.update([], rules: rules, now: 4)
        #expect(!d.activeModifiers.contains("build"))
    }

    @Test func genericCatchesUnknownHeavyProcess() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        func zig(_ t: Double) -> [ProcessSample] { [ProcessSample(pid: 300, ppid: 1, start: 1, cpuNanos: UInt64(t * 6 * 1e9), name: "zig")] }
        for t in stride(from: 0.0, through: 24, by: 2) { d.update(zig(t), rules: rules, now: t) }
        #expect(d.matches["generic"]?.active == true)
        #expect(d.matches["generic"]?.processes == "zig")
        #expect(d.activeModifiers == ["heavy"])
    }

    @Test func genericSumsAProcessTree() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        // `make -j8` with an unlisted compiler: eight single-core children under one shell.
        func tree(_ t: Double) -> [ProcessSample] {
            [ProcessSample(pid: 10, ppid: 1, start: 1, cpuNanos: 0, name: "Terminal"),
             ProcessSample(pid: 11, ppid: 10, start: 1, cpuNanos: 0, name: "zsh")]
            + (0..<8).map { ProcessSample(pid: Int32(400 + $0), ppid: 11, start: 1, cpuNanos: UInt64(t * 1e9), name: "zigc") }
        }
        for t in stride(from: 0.0, through: 24, by: 2) { d.update(tree(t), rules: rules, now: t) }
        #expect(d.matches["generic"]?.active == true)
        #expect(d.matches["generic"]?.processes == "zigc ×8")
        // Separate one-core processes in different apps do not add up.
        var e = WorkloadDetector()
        func apart(_ t: Double) -> [ProcessSample] {
            (0..<8).map { ProcessSample(pid: Int32(500 + $0), ppid: 1, start: 1, cpuNanos: UInt64(t * 1e9), name: "app\($0)") }
        }
        for t in stride(from: 0.0, through: 24, by: 2) { e.update(apart(t), rules: rules, now: t) }
        #expect(e.matches["generic"]?.active != true)
    }

    @Test func longProcessNamesMatchDespiteKernelTruncation() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        // The kernel reports at most 32 characters.
        func vm(_ t: Double) -> [ProcessSample] {
            [ProcessSample(pid: 60, ppid: 1, start: 1, cpuNanos: UInt64(t * 3 * 1e9), name: "com.apple.Virtualization.Virtual")]
        }
        for t in stride(from: 0.0, through: 14, by: 2) { d.update(vm(t), rules: rules, now: t) }
        #expect(d.matches["vm"]?.active == true)
    }

    @Test func scanGateLearnsBackgroundLoad() {
        var g = ScanGate()
        var now = 0.0
        var open = false
        // Busy-ish idle Mac: 170 % background. After learning, it stays closed.
        for _ in 0..<60 { open = g.shouldScan(machineCPU: 170, lowestThreshold: 100, tracking: false, now: now); now += 2 }
        #expect(!open)
        // A build adds 800 %: opens at once.
        let opens = g.shouldScan(machineCPU: 970, lowestThreshold: 100, tracking: false, now: now)
        #expect(opens)
        // While tracking it stays open and does not learn the build as background.
        let before = g.baseline!
        for _ in 0..<300 { _ = g.shouldScan(machineCPU: 970, lowestThreshold: 100, tracking: true, now: now); now += 2 }
        #expect(g.baseline == before)
        // Unknown load (first call): scan.
        var fresh = ScanGate()
        let unknown = fresh.shouldScan(machineCPU: nil, lowestThreshold: 100, tracking: false, now: 0)
        #expect(unknown)
    }

    @Test func reusedPidIsNotACpuSpike() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        d.update([ProcessSample(pid: 7, ppid: 1, start: 1, cpuNanos: 500_000_000_000, name: "old")], rules: rules, now: 0)
        // Same pid, new process that started since: its own CPU only (0.1 s over 2 s = 5 %).
        d.update([ProcessSample(pid: 7, ppid: 1, start: 2, cpuNanos: 100_000_000, name: "new")], rules: rules, now: 2)
        #expect((d.matches["generic"]?.cpuPercent ?? 0) < 10)
    }

    @Test func migrationAddsHeavyModifier() {
        var cfg = ThermalConfig.default
        cfg.modifiers.removeAll { $0.id == "heavy" }
        cfg.version = 2
        let changed = cfg.migrate()
        #expect(changed && cfg.modifier("heavy") != nil && cfg.version == 3)
        #expect(cfg.effectiveWorkloads.count == BuiltIn.workloads.count)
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

@Suite struct AutomationTests {
    @Test func conditionHoldsIsUnknownWithoutTheAppsReport() {
        var c = AutomationContext()
        c.onBattery = true
        #expect(AutomationRule.holds(.onBattery, in: c, userContextFresh: false) == true)
        #expect(AutomationRule.holds(.onPower, in: c, userContextFresh: false) == false)
        #expect(AutomationRule.holds(.inCall, in: c, userContextFresh: false) == nil)
        c.user.inCall = true
        #expect(AutomationRule.holds(.inCall, in: c, userContextFresh: true) == true)
    }

    private func ctx(_ f: (inout AutomationContext) -> Void) -> AutomationContext {
        var c = AutomationContext()
        c.user.reportedAt = Date()
        f(&c)
        return c
    }

    @Test func highestPriorityProfileRuleWinsAndModifiersStack() {
        var rules = BuiltIn.rules.map { r -> AutomationRule in var r = r; r.enabled = true; return r }
        rules.append(AutomationRule(id: "x", name: "x", priority: 10, conditions: [.onBattery], action: .profile("balanced")))
        var e = RuleEngine()
        let r = e.evaluate(rules, context: ctx { $0.onBattery = true; $0.user.inCall = true }, now: Date())
        #expect(r.profile == "silent")          // battery (50) beats x (10)
        #expect(r.modifiers == ["call"])        // call rule switches the modifier
        #expect(r.matching.contains("battery") && r.matching.contains("call"))
    }

    @Test func manualPickWinsUntilSituationChanges() {
        var rules = BuiltIn.rules
        rules[rules.firstIndex { $0.id == "battery" }!].enabled = true
        var e = RuleEngine()
        let battery = ctx { $0.onBattery = true }
        #expect(e.evaluate(rules, context: battery, now: Date()).profile == "silent")
        e.userPickedProfile()
        #expect(e.evaluate(rules, context: battery, now: Date()).profile == nil) // manual wins
        _ = e.evaluate(rules, context: ctx { $0.onBattery = false }, now: Date()) // plugged in
        #expect(e.evaluate(rules, context: battery, now: Date()).profile == "silent") // rules again
    }

    @Test func staleUserContextIsIgnored() {
        var e = RuleEngine()
        var c = AutomationContext()
        c.user.inCall = true
        c.user.reportedAt = Date(timeIntervalSinceNow: -3600) // app quit an hour ago
        #expect(e.evaluate(BuiltIn.rules, context: c, now: Date()).modifiers.isEmpty)
    }

    @Test func timeWindowWrapsMidnight() {
        let night = Condition.timeWindow(fromMinute: 22 * 60, toMinute: 8 * 60)
        #expect(night.isTrue(in: ctx { $0.minuteOfDay = 23 * 60 }))
        #expect(night.isTrue(in: ctx { $0.minuteOfDay = 7 * 60 }))
        #expect(!night.isTrue(in: ctx { $0.minuteOfDay = 12 * 60 }))
    }

    @Test func rulesRoundTripThroughJSON() throws {
        let data = try ThermalJSON.encoder().encode(BuiltIn.rules)
        #expect(try ThermalJSON.decoder().decode([AutomationRule].self, from: data) == BuiltIn.rules)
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

@Suite struct HistoryTests {
    private func sample(_ t: Double, cpu: Double = 50, hot: Double = 60, rpm: Double = 0) -> HistorySample {
        HistorySample(time: t, cpu: cpu, gpu: 40, hotspot: hot, rpm: [rpm, rpm])
    }

    @Test func bucketsAverageTemperaturesAndKeepPeak() {
        var h = HistoryStore()
        h.record(sample(0, cpu: 50, hot: 60))
        h.record(sample(2, cpu: 60, hot: 90)) // same 5 s bucket
        h.record(sample(5, cpu: 70, hot: 70)) // next bucket
        h.flush()
        let q = h.query(since: 0, maxPoints: 100)
        #expect(q.count == 2)
        #expect(q[0].cpu == 55)
        #expect(q[0].hotspot == 90)
        #expect(q[1].cpu == 70)
    }

    @Test func downsamplesToMaxPoints() {
        var h = HistoryStore()
        for i in 0..<1000 { h.record(sample(Double(i) * 5, hot: i == 500 ? 99 : 60)) }
        h.flush()
        let q = h.query(since: 0, maxPoints: 100)
        #expect(q.count <= 100)
        #expect(q.contains { $0.hotspot == 99 }) // the single peak survives downsampling
    }

    @Test func keepsOnlyTheLast24Hours() {
        var h = HistoryStore()
        for i in 0..<(HistoryStore.capacity + 50) { h.record(sample(Double(i) * 5)) }
        h.flush()
        #expect(h.count <= HistoryStore.capacity + 1)
        #expect((h.times.last ?? 0) - (h.times.first ?? 0) <= HistoryStore.span)
    }

    @Test func roundTripsThroughCompactJSON() throws {
        var h = HistoryStore()
        for i in 0..<20 { h.record(sample(Double(i) * 5, rpm: Double(i * 100))) }
        h.event(HistoryEvent(time: 10, kind: "modifier", text: "Build on"))
        h.flush()
        let data = try ThermalJSON.encoder().encode(h)
        let back = try ThermalJSON.decoder().decode(HistoryStore.self, from: data)
        #expect(back.query(since: 0, maxPoints: 100) == h.query(since: 0, maxPoints: 100))
        #expect(back.events.count == 1)
    }
}

@Suite struct ConflictTests {
    @Test func findsKnownFanToolsByProcessName() {
        let found = FanToolConflicts.find(in: ["Macs Fan Control", "com.crystalidea.macsfancontrol.smcwrite", "Safari", "TG Pro"])
        #expect(found == ["Macs Fan Control", "TG Pro"])
        #expect(FanToolConflicts.find(in: ["Safari", "cargo"]).isEmpty)
    }
}

@Suite struct ValidationTests {
    @Test func defaultConfigIsUnchanged() throws {
        let c = ThermalConfig.default
        #expect(try c.validated() == c)
    }

    @Test func safetyCannotBeDisabledOrInverted() throws {
        var c = ThermalConfig.default
        c.safety.source = SensorSource([], aggregate: .max)
        c.safety.releaseCelsius = 120
        c.safety.triggerCelsius = 150
        let v = try c.validated()
        #expect(v.safety.source.inputs.contains("group:cpu"))
        #expect(v.safety.triggerCelsius == 105)
        #expect(v.safety.releaseCelsius <= v.safety.triggerCelsius - 3)
    }

    @Test func frozenRampAndBadCurvesAreFixedOrRejected() throws {
        var c = ThermalConfig.default
        var p = BuiltIn.balanced
        p.id = "mine"
        guard case .curve(var curve) = p.mode(forFan: 0) else { Issue.record("no curve"); return }
        curve.rampUpPercentPerSecond = 0
        p.fans = [.curve(curve)]
        c.profiles.append(p)
        let v = try c.validated()
        if case .curve(let fixed) = v.profile("mine")?.mode(forFan: 0) { #expect(fixed.rampUpPercentPerSecond >= 1) }

        curve.points = [CurvePoint(60, 0)]
        p.fans = [.curve(curve)]
        c.profiles[c.profiles.count - 1] = p
        #expect(throws: ConfigError.self) { try c.validated() }
    }

    @Test func rulesPointingAtDeletedProfilesAreDisabled() throws {
        var c = ThermalConfig.default
        c.rules = [AutomationRule(id: "x", name: "x", priority: 10, conditions: [.onBattery], action: .profile("gone"))]
        #expect(try c.validated().rules?.first?.enabled == false)
    }
}

@Suite struct PinTests {
    private func ctx(battery: Bool, call: Bool = false, fresh: Bool = true) -> AutomationContext {
        var c = AutomationContext()
        c.onBattery = battery
        c.user.inCall = call
        c.user.reportedAt = fresh ? Date() : Date(timeIntervalSinceNow: -3600)
        return c
    }
    private let rules = [
        AutomationRule(id: "battery", name: "b", priority: 50, conditions: [.onBattery], action: .profile("silent")),
        AutomationRule(id: "call", name: "c", priority: 100, conditions: [.inCall], action: .modifier("call")),
    ]

    @Test func secondPickKeepsThePin() {
        var e = RuleEngine()
        #expect(e.evaluate(rules, context: ctx(battery: true), now: Date()).profile == "silent")
        e.userPickedProfile()
        #expect(e.evaluate(rules, context: ctx(battery: true), now: Date()).profile == nil)
        e.userPickedProfile() // picks again
        #expect(e.evaluate(rules, context: ctx(battery: true), now: Date()).profile == nil)
    }

    @Test func modifierRulesAndStaleReportsDontClearThePin() {
        var e = RuleEngine()
        _ = e.evaluate(rules, context: ctx(battery: true), now: Date())
        e.userPickedProfile()
        #expect(e.evaluate(rules, context: ctx(battery: true, call: true), now: Date()).pinned) // call starts
        #expect(e.evaluate(rules, context: ctx(battery: true, fresh: false), now: Date()).pinned) // report stale
        #expect(!e.evaluate(rules, context: ctx(battery: false), now: Date()).pinned) // plugged in: cleared
        #expect(e.evaluate(rules, context: ctx(battery: true), now: Date()).profile == "silent")
    }
}

@Suite struct DetectionReviewTests {
    @Test func scanGateBackstopCatchesARiseFromAPlateau() {
        var g = ScanGate()
        var t = 0.0
        // 30 minutes at 190 % (below the 200 % VM threshold): the baseline absorbs it.
        var scans = 0
        while t < 1800 { if g.shouldScan(machineCPU: 190, lowestThreshold: 200, tracking: false, now: t) { scans += 1 }; t += 2 }
        // Then 250 %: within a minute the gate must open at least twice in a row.
        var opened = 0
        let end = t + 60
        while t < end { if g.shouldScan(machineCPU: 250, lowestThreshold: 200, tracking: false, now: t) { opened += 1 }; t += 2 }
        #expect(opened >= 2)
    }

    @Test func quietMachineStaysClosed() {
        var g = ScanGate()
        var opened = 0
        for i in 0..<600 { if g.shouldScan(machineCPU: 60, lowestThreshold: 100, tracking: false, now: Double(i) * 2) { opened += 1 } }
        #expect(opened <= 1) // only the very first call may open (no baseline yet)
    }

    @Test func shortLivedChildrenCountTowardsTheTree() {
        var d = WorkloadDetector()
        let rules = [WorkloadRule(id: "cpp", name: "C", processes: ["make"], minCPUPercent: 200, sustainSeconds: 0, modifier: "build")]
        let s = UInt64(1_000_000_000)
        d.update([ProcessSample(pid: 10, ppid: 1, start: 1, cpuNanos: 0, childNanos: 0, name: "make")], rules: rules, now: 0)
        // 2 s later make itself used little, but its exited compilers used 8 s of CPU (400 %).
        d.update([ProcessSample(pid: 10, ppid: 1, start: 1, cpuNanos: s / 10, childNanos: 8 * s, name: "make")], rules: rules, now: 2)
        #expect((d.matches["cpp"]?.cpuPercent ?? 0) >= 390)
    }

    @Test func interpreterArgumentsMatch() {
        let names: Set<String> = ["tsc", "gradle", "plexus-classworlds"]
        #expect(WorkloadDetector.matches(ProcessSample(pid: 1, ppid: 1, start: 0, cpuNanos: 0, name: "node", args: ["tsc"]), names))
        #expect(WorkloadDetector.matches(ProcessSample(pid: 1, ppid: 1, start: 0, cpuNanos: 0, name: "java", args: ["gradle-launcher-8.5.jar"]), names))
        #expect(WorkloadDetector.matches(ProcessSample(pid: 1, ppid: 1, start: 0, cpuNanos: 0, name: "java", args: ["plexus-classworlds-2.8.0.jar"]), names))
        #expect(!WorkloadDetector.matches(ProcessSample(pid: 1, ppid: 1, start: 0, cpuNanos: 0, name: "node", args: ["server.js"]), names))
    }
}

@Suite struct MonotonicClockTests {
    @Test func tracksWallTimeAndNeverGoesBack() {
        let a = MonotonicClock.now
        let b = MonotonicClock.now
        #expect(b >= a)
        #expect(abs(MonotonicClock.now - Date().timeIntervalSinceReferenceDate) < 5)
    }
}

@Suite struct SelfTestTests {
    private func obs(_ t: Double, rpm: Double, manual: Bool, ftst: Bool, blocked: Bool = false) -> SelfTestRun.Observation {
        .init(now: t, rpm: [rpm, rpm], minRPM: [1350, 1350], maxRPM: [5777, 5777],
              manual: [manual, manual], ftstSet: ftst, unlockBlocked: blocked)
    }

    @Test func passesWhenFansSpinUpAndComeBack() {
        var run = SelfTestRun()
        #expect(run.step(obs(0, rpm: 1350, manual: false, ftst: false)) == [.percent(50), .percent(50)])
        #expect(run.step(obs(5, rpm: 1350, manual: false, ftst: true)) == [.percent(50), .percent(50)]) // unlocking
        #expect(run.step(obs(12, rpm: 3500, manual: true, ftst: true)) == [.system, .system])          // fast enough
        #expect(run.step(obs(13, rpm: 3400, manual: true, ftst: true)) == [.system, .system])          // still releasing
        let last = run.step(obs(15, rpm: 3000, manual: false, ftst: false))
        #expect(last == nil)
        #expect(run.finished)
        #expect(run.steps.map(\.ok) == [true, true])
    }

    @Test func failsWhenTheFansNeverTurnManual() {
        var run = SelfTestRun()
        _ = run.step(obs(0, rpm: 1350, manual: false, ftst: false))
        let cmds = run.step(obs(41, rpm: 1350, manual: false, ftst: true))
        #expect(cmds == [.system, .system])
        #expect(run.steps.first?.ok == false)
        _ = run.step(obs(43, rpm: 1350, manual: false, ftst: false))
        #expect(run.finished)
    }

    @Test func blockedUnlockFailsAtOnceAndReleaseTimeoutIsReported() {
        var run = SelfTestRun()
        _ = run.step(obs(0, rpm: 1350, manual: false, ftst: false))
        _ = run.step(obs(1, rpm: 1350, manual: false, ftst: true, blocked: true))
        #expect(run.steps.first?.ok == false)
        _ = run.step(obs(20, rpm: 1350, manual: false, ftst: true)) // Ftst never clears
        #expect(run.finished)
        #expect(run.steps.last?.ok == false)
        #expect(run.steps.last?.detail.contains("Ftst") == true)
    }

    @Test func abortIsRecorded() {
        var run = SelfTestRun()
        _ = run.step(obs(0, rpm: 1350, manual: false, ftst: false))
        run.abort("emergency cooling started")
        #expect(run.finished)
        #expect(run.step(obs(1, rpm: 1350, manual: false, ftst: false)) == nil)
        let report = SelfTestReport(started: Date(), os: "x", automatic: false, steps: run.steps)
        #expect(report.passed == nil) // not finished as a report until the daemon stamps it
    }
}

@Suite struct LearnTests {
    private func sample(_ pid: Int32, _ name: String, cpuSeconds: Double, args: [String] = []) -> ProcessSample {
        ProcessSample(pid: pid, ppid: 1, start: 1, cpuNanos: UInt64(cpuSeconds * 1e9), name: name, args: args)
    }

    @Test func suggestsAnUnknownBusyProcessAfterAMinute() {
        var d = WorkloadDetector()
        let rules = BuiltIn.workloads
        var cpu = 0.0
        for t in stride(from: 0.0, through: 80, by: 2) {
            d.update([sample(50, "zig", cpuSeconds: cpu), sample(51, "cargo", cpuSeconds: cpu)], rules: rules, now: t)
            cpu += 2 * 4 // 400 % each
        }
        let names = d.learner.suggestions.map(\.name)
        #expect(names == ["zig"]) // cargo is known (Rust rule)
        #expect((d.learner.suggestions.first?.peakCPU ?? 0) >= 390)
    }

    @Test func interpretersAreNamedByTheirScriptAndSystemProcessesAreSkipped() {
        #expect(WorkloadLearner.learnName(sample(1, "node", cpuSeconds: 0, args: ["eleventy.js"])) == "eleventy")
        #expect(WorkloadLearner.learnName(sample(1, "zig", cpuSeconds: 0)) == "zig")
        // Arguments that aren't plain tool names are never used (they could hold secrets).
        #expect(WorkloadLearner.learnName(sample(1, "python3", cpuSeconds: 0, args: ["token=abc123"])) == "python3")
        #expect(WorkloadLearner.learnName(sample(1, "node", cpuSeconds: 0, args: ["{\"key\":1}"])) == "node")
        var l = WorkloadLearner()
        for t in stride(from: 0.0, through: 90, by: 2) {
            l.update(unclaimed: [(sample(1, "mds_stores", cpuSeconds: 0), 300), (sample(2, "com.apple.foo", cpuSeconds: 0), 300)],
                     known: [], now: t)
        }
        #expect(l.suggestions.isEmpty)
    }

    @Test func addingCreatesALearnedRuleAndHidesTheSuggestion() {
        var c = ThermalConfig.default
        let s = [WorkloadSuggestion(name: "zig", heavySeconds: 90, peakCPU: 600, lastSeen: 0),
                 WorkloadSuggestion(name: "blender-cli", heavySeconds: 70, peakCPU: 300, lastSeen: 0)]
        c.addLearnedWorkload("zig", modifier: "build")
        c.addLearnedWorkload("zig", modifier: "build") // no duplicate
        #expect(c.effectiveWorkloads.first { $0.id == "learned-build" }?.processes == ["zig"])
        c.dismissSuggestion("blender-cli")
        #expect(c.openSuggestions(s).isEmpty)
        #expect(BuiltIn.workloads.allSatisfy { r in c.effectiveWorkloads.contains { $0.id == r.id } }) // built-ins kept
    }
}
