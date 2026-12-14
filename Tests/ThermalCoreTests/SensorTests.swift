// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import ThermalCore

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
        var now = 0.0, v = 50.0
        for _ in 0..<60 { now += 1; t.update(v, now: now) }
        #expect(t.trend == .stable)
        for _ in 0..<70 { now += 1; v += 5.0 / 60; t.update(v, now: now) } // 5 °C/min for over a minute
        #expect(t.trend == .rising)
        #expect(abs((t.rate ?? 0) - 5) < 0.6)
        for _ in 0..<60 { now += 1; v += 1.5 / 60; t.update(v, now: now) } // 1.5 °C/min: still rising (hysteresis)
        #expect(t.trend == .rising)
        for _ in 0..<70 { now += 1; t.update(v, now: now) } // flat
        #expect(t.trend == .stable)
        for _ in 0..<45 { now += 1; v -= 6.0 / 60; t.update(v, now: now) }
        #expect(t.trend == .falling)
    }

    @Test func aSuddenJumpReadsAsTheChangeOverAMinute() {
        var t = TrendTracker()
        var now = 0.0
        for _ in 0..<60 { now += 1; t.update(50, now: now) }
        var peak = 0.0
        for _ in 0..<120 { now += 1; t.update(53, now: now); peak = max(peak, t.rate ?? 0) } // +3 °C at once
        #expect(peak <= 3.7)  // was 18 °C/min: 3 °C over the 10 s minimum history
        #expect(peak >= 2.5)
        #expect(t.trend == .stable) // a minute later it has settled
    }

    @Test func noiseStaysStable() {
        var t = TrendTracker()
        for i in 0..<180 { t.update(50 + (i.isMultiple(of: 2) ? 0.6 : -0.6), now: Double(i)) }
        #expect(t.trend == .stable)
        #expect(abs(t.rate ?? 9) < 0.5)
    }

    @Test func noRateBeforeHalfAMinute() {
        var t = TrendTracker()
        for i in 0..<25 { t.update(50 + Double(i), now: Double(i)) }
        #expect(t.rate == nil)
        #expect(t.trend == .stable)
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
