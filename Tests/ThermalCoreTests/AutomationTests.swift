// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import ThermalCore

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

@Suite struct InputValidationTests {
    @Test func pinnedFixedSpeedIsClamped() throws {
        #expect(try FanMode.fixed(percent: 1e300).validated() == .fixed(percent: 100))
        #expect(try FanMode.fixed(percent: -5).validated() == .fixed(percent: 0))
    }

    @Test func pinnedCurveIsValidatedLikeAProfileCurve() throws {
        var c = Curve(points: [.init(90, 100), .init(50, 0)])
        c.rampUpPercentPerSecond = 0
        guard case .curve(let v) = try FanMode.curve(c).validated() else { Issue.record("not a curve"); return }
        #expect(v.points.first?.celsius == 50)  // sorted
        #expect(v.rampUpPercentPerSecond >= 1) // a ramp of 0 would freeze the fan
        let tooMany = Curve(points: (0..<40).map { CurvePoint(Double(30 + $0), Double($0)) })
        #expect(throws: ConfigError.self) { try FanMode.curve(tooMany).validated() }
    }

    @Test func conditionsAndWorkloadsAreClamped() throws {
        var c = ThermalConfig.default
        c.rules = [AutomationRule(id: "r", name: "r", priority: 1, conditions: [.batteryBelow(percent: 1e300), .timeWindow(fromMinute: -5, toMinute: 99999)],
                                  action: .profile(c.profiles[0].id))]
        c.workloads = [WorkloadRule(id: "w", name: "w", processes: ["x"], minCPUPercent: .infinity, modifier: "missing")]
        let v = try c.validated()
        #expect(v.rules?.first?.conditions == [.batteryBelow(percent: 100), .timeWindow(fromMinute: 0, toMinute: 1439)])
        #expect(v.workloads?.first?.minCPUPercent == 150)
        #expect(v.workloads?.first?.enabled == false) // modifier doesn't exist
    }

    @Test func oversizedConfigsAreRefused() {
        var c = ThermalConfig.default
        c.rules = (0..<200).map { AutomationRule(id: "r\($0)", name: "r", priority: 1, conditions: [], action: .profile("balanced")) }
        #expect(throws: ConfigError.self) { try c.validated() }
        var d = ThermalConfig.default
        d.profiles[0].name = String(repeating: "x", count: 10_000)
        #expect((try? d.validated())?.profiles[0].name.count == 120)
    }
}

@Suite struct VersionTests {
    @Test func versionConstantMatchesTheVersionFile() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("VERSION")
        let version = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(ThermalVersion.current == version)
    }

    @Test func mismatchNote() {
        #expect(ThermalVersion.mismatch(daemon: ThermalVersion.current) == nil)
        #expect(ThermalVersion.mismatch(daemon: "0.2.0")?.contains("0.2.0") == true)
        #expect(ThermalVersion.mismatch(daemon: nil) != nil)
    }
}
