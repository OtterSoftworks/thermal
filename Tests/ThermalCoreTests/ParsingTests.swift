// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import ThermalCore

@Suite struct ParseTests {
    @Test func durations() throws {
        #expect(try Parse.duration("90s") == 90)
        #expect(try Parse.duration("15m") == 900)
        #expect(try Parse.duration("1.5h") == 5400)
        #expect(try Parse.duration("10") == 600) // bare number = minutes
        #expect(try Parse.duration("2H") == 7200)
        for bad in ["", "abc", "10x", "0s", "-5m", "25h", "nan", "infm"] {
            #expect(throws: ParseError.self) { try Parse.duration(bad) }
        }
    }

    @Test func curvePoints() throws {
        let pts = try Parse.curvePoints("85:65, 60:0,70:25")
        #expect(pts.map(\.celsius) == [60, 70, 85]) // sorted
        #expect(pts.map(\.percent) == [0, 25, 65])
        for bad in ["60:0", "60:0,70", "60:0,70:101", "10:0,70:20", "60:0,60.5:20", "60:0,:20", "a:b,c:d"] {
            #expect(throws: ParseError.self) { try Parse.curvePoints(bad) }
        }
    }

    @Test func fanPins() throws {
        #expect(try Parse.fanPin("clear", minRPM: 1000, maxRPM: 5000) == nil)
        #expect(try Parse.fanPin("AUTO", minRPM: 1000, maxRPM: 5000) == .system)
        #expect(try Parse.fanPin("55%", minRPM: 1000, maxRPM: 5000) == .fixed(percent: 55))
        #expect(try Parse.fanPin("150%", minRPM: 1000, maxRPM: 5000) == .fixed(percent: 100))
        #expect(try Parse.fanPin("3000rpm", minRPM: 1000, maxRPM: 5000) == .fixed(percent: 50))
        #expect(try Parse.fanPin("500rpm", minRPM: 1000, maxRPM: 5000) == .fixed(percent: 0))
        for bad in ["fast", "3000", "%", "rpm", "nan%"] {
            #expect(throws: ParseError.self) { try Parse.fanPin(bad, minRPM: 1000, maxRPM: 5000) }
        }
        // No speed range reported: rpm can't be converted.
        #expect(throws: ParseError.self) { try Parse.fanPin("3000rpm", minRPM: 0, maxRPM: 0) }
    }

    @Test func onOff() throws {
        #expect(try Parse.onOff("on"))
        #expect(try !Parse.onOff("OFF"))
        #expect(throws: ParseError.self) { try Parse.onOff("yes") }
    }

    @Test func profileIDs() {
        #expect(Parse.profileID(fromName: "My Quiet Desk") == "my-quiet-desk")
        #expect(Parse.profileID(fromName: "Café 2") == "café-2")
    }

    @Test func durationsFormat() {
        #expect(formatDuration(45) == "45s")
        #expect(formatDuration(125) == "2m 05s")
        #expect(formatDuration(3900) == "1h 05m")
        #expect(formatDuration(-3) == "0s")
        #expect(formatDuration(.infinity) == "0s")
    }

    @Test func modifierSummary() {
        let m = Modifier(id: "x", name: "X", minPercent: 25, curveOffset: 8, maxPercent: 60,
                         cooldown: Cooldown(minSeconds: 0, maxSeconds: 0))
        #expect(m.effectSummary() == "at least 25 % · ramps 8 °C earlier · at most 60 %")
        #expect(m.effectSummary { "\(Int($0 * 1.8)) °F" } == "at least 25 % · ramps 14 °F earlier · at most 60 %")
    }

    @Test func statusReason() {
        var r = StatusReason(profileName: "Balanced")
        #expect(r.text == "Balanced")
        r.profileRule = "On battery"
        r.hasOverrides = true
        var m = ActiveModifier(id: "build", name: "Build", phase: "active", remaining: nil)
        m.because = "rustc ×4"
        r.modifiers = [m]
        r.unlocking = true
        #expect(r.text == "Balanced (rule: On battery) + manual override + Build because rustc ×4 · taking control…")
        r.emergency = true
        #expect(r.text.hasPrefix("EMERGENCY: all fans to max — Balanced"))
        #expect(!r.text.contains("°")) // clients add temperatures in the user's unit
        r.noFans = true
        #expect(r.text.contains("no fans"))
    }
}

@Suite struct ThermalActionTests {
    private func action(_ s: String) -> ThermalAction? { URL(string: s).flatMap(ThermalAction.init(url:)) }

    @Test func boost() {
        #expect(action("thermal://boost") == .boost(minutes: 15))
        #expect(action("thermal://boost?minutes=30") == .boost(minutes: 30))
        #expect(action("thermal://boost/off") == .boost(minutes: nil))
        #expect(action("THERMAL://Boost/Toggle") == .boostToggle)
        #expect(action("thermal://boost/sideways") == nil)
    }

    @Test func minutesAreBounded() {
        for bad in ["0", "-5", "1441", "nan", "inf", "abc", ""] {
            #expect(action("thermal://boost?minutes=\(bad)") == nil, "minutes=\(bad)")
        }
        #expect(action("thermal://boost?minutes=1440") == .boost(minutes: 1440))
    }

    @Test func profilesModifiersPins() {
        #expect(action("thermal://profile/silent") == .profile("silent"))
        #expect(action("thermal://profile/next") == .nextProfile)
        #expect(action("thermal://profile") == nil)
        #expect(action("thermal://profile/a/b") == nil)
        #expect(action("thermal://modifier/build/on?minutes=20") == .modifier("build", on: true, minutes: 20))
        #expect(action("thermal://mod/build/off") == .modifier("build", on: false, minutes: nil))
        #expect(action("thermal://modifier/build/maybe") == nil)
        #expect(action("thermal://pins/clear") == .clearPins)
        #expect(action("thermal://pins") == nil)
    }

    @Test func openAndForeignSchemes() {
        #expect(action("thermal://") == .open(nil))
        #expect(action("thermal://open/sensors") == .open("sensors"))
        #expect(action("https://boost") == nil)
        #expect(action("thermal://format/disk") == nil)
    }

    /// Links from other apps need permission for anything but opening the window.
    @Test func onlyOpeningIsHarmless() {
        #expect(action("thermal://open")?.changesFans == false)
        for s in ["thermal://boost", "thermal://profile/max", "thermal://pins/clear", "thermal://modifier/build/off"] {
            #expect(action(s)?.changesFans == true, "\(s)")
        }
    }
}

@Suite struct HistorySummaryTests {
    @Test func summarizes() {
        let samples = [
            HistorySample(time: 0, cpu: 40, gpu: 35, hotspot: 50, rpm: [0, 0]),
            HistorySample(time: 5, cpu: 60, gpu: nil, hotspot: 72, rpm: [2000, 2100]),
            HistorySample(time: 10, cpu: 50, gpu: 45, hotspot: 61, rpm: [1500]),
            HistorySample(time: 15, cpu: nil, gpu: nil, hotspot: nil, rpm: []),
        ]
        let s = HistorySummary(samples)
        #expect(s.seconds == 15)
        #expect(s.cpuMean == 50)
        #expect(s.cpuMax == 60)
        #expect(s.gpuMean == 40)
        #expect(s.hotspotMax == 72)
        #expect(s.fansOnShare == 0.5)
        #expect(s.rpmMax == 2100)
    }

    @Test func empty() {
        let s = HistorySummary([])
        #expect(s.seconds == 0 && s.cpuMean == nil && s.fansOnShare == 0 && s.rpmMax == 0)
    }
}

@Suite struct ConditionTests {
    @Test func power() {
        var c = AutomationContext()
        c.onBattery = true
        c.batteryPercent = 15
        #expect(Condition.batteryBelow(percent: 20).isTrue(in: c))
        #expect(!Condition.batteryBelow(percent: 10).isTrue(in: c))
        c.onBattery = false
        #expect(!Condition.batteryBelow(percent: 20).isTrue(in: c)) // only on battery
        c.lowPowerMode = true
        #expect(Condition.lowPowerMode.isTrue(in: c))
    }

    @Test func pressureLidDisplay() {
        var c = AutomationContext()
        c.thermalPressure = 2
        #expect(Condition.thermalPressure(atLeast: 2).isTrue(in: c))
        #expect(!Condition.thermalPressure(atLeast: 3).isTrue(in: c))
        c.lidClosed = true
        #expect(Condition.lidClosed.isTrue(in: c))
        #expect(!Condition.externalDisplay.isTrue(in: c))
        c.user.externalDisplays = 1
        #expect(Condition.externalDisplay.isTrue(in: c))
    }

    @Test func apps() {
        var c = AutomationContext()
        c.user.runningApps = ["com.apple.FinalCut", "Xcode"]
        c.user.frontmostApp = ["com.apple.dt.Xcode", "Xcode"]
        #expect(Condition.appRunning(["Xcode", "Other"]).isTrue(in: c))
        #expect(!Condition.appRunning(["Logic"]).isTrue(in: c))
        #expect(Condition.appFrontmost(["com.apple.dt.Xcode"]).isTrue(in: c))
        #expect(!Condition.appFrontmost(["com.apple.FinalCut"]).isTrue(in: c))
    }

    @Test func timeWindows() {
        var c = AutomationContext()
        c.minuteOfDay = 23 * 60
        #expect(Condition.timeWindow(fromMinute: 22 * 60, toMinute: 7 * 60).isTrue(in: c)) // over midnight
        c.minuteOfDay = 6 * 60
        #expect(Condition.timeWindow(fromMinute: 22 * 60, toMinute: 7 * 60).isTrue(in: c))
        c.minuteOfDay = 12 * 60
        #expect(!Condition.timeWindow(fromMinute: 22 * 60, toMinute: 7 * 60).isTrue(in: c))
        #expect(Condition.timeWindow(fromMinute: 9 * 60, toMinute: 17 * 60).isTrue(in: c))
        #expect(!Condition.timeWindow(fromMinute: 9 * 60, toMinute: 12 * 60).isTrue(in: c)) // end is exclusive
        #expect(Condition.timeWindow(fromMinute: 480, toMinute: 480).isTrue(in: c)) // all day
    }
}

/// JSON written by 0.3.0 (Tests/Fixtures) must keep decoding: configs on disk, and app/fanctl
/// talking to a daemon of another version.
@Suite struct WireCompatibilityTests {
    private func fixture(_ name: String) throws -> Data {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: dir.appendingPathComponent("Fixtures/\(name)"))
    }

    @Test func config() throws {
        let c = try ThermalJSON.decoder().decode(ThermalConfig.self, from: fixture("config-0.3.0.json"))
        let v = try c.validated()
        #expect(v.profile("balanced") != nil)
        #expect(v.activeProfile == c.activeProfile)
    }

    @Test func status() throws {
        let st = try ThermalJSON.decoder().decode(ThermalStatus.self, from: fixture("status-0.3.0.json"))
        #expect(st.profileID == "balanced")
        #expect(st.fans.count == 2)
        #expect(st.overrides[1] == .fixed(percent: 40))
        #expect(st.daemonVersion == "0.3.0")
    }

    @Test func summary() throws {
        let s = try ThermalJSON.decoder().decode(ThermalSummary.self, from: fixture("summary-0.3.0.json"))
        #expect(s.profileID == "balanced")
        #expect(s.maxRPM == 2500)
        #expect(ThermalVersion.mismatch(daemon: s.daemonVersion) == nil || ThermalVersion.current != "0.3.0")
    }

    /// Fields added later are optional: a daemon from before 0.3 sends none of them.
    @Test func olderSummaryWithoutNewFields() throws {
        let json = #"{"boosting":false,"emergency":false,"maxRPM":0,"profileID":"silent"}"#
        let s = try ThermalJSON.decoder().decode(ThermalSummary.self, from: Data(json.utf8))
        #expect(s.daemonVersion == nil && s.configNotice == nil)
        #expect(ThermalVersion.mismatch(daemon: nil) != nil)
    }
}
