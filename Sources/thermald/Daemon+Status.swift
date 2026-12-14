// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SMCKit
import ThermalCore

// Status for clients, assembled only on request from the last tick.

extension Daemon {
    /// - Parameter detail: include every sensor (a full read, cached for 2 s). Without it the
    ///   status costs only a few fan reads on top of the last tick.
    func statusData(detail: Bool, includeSuggestions: Bool) -> Data? {
        guard let l = last else { return nil }
        if !detail, let c = statusCache, c.tick == l.now, c.suggestions == includeSuggestions { return c.data }
        let data = buildStatus(l, detail: detail, includeSuggestions: includeSuggestions)
        if !detail, let data { statusCache = (l.now, includeSuggestions, data) }
        return data
    }

    private func buildStatus(_ l: TickState, detail: Bool, includeSuggestions: Bool) -> Data? {
        var snapshot = l.snapshot
        if detail {
            let now = MonotonicClock.now
            if let c = detailCache, now - c.time < 2 { snapshot = c.snapshot } else {
                snapshot = sensorHold.apply(sensors.read(sensors.fullPlan), now: now)
                detailCache = (now, snapshot)
            }
        }
        var st = makeStatus(l, snapshot: snapshot, includeSensors: detail)
        st.hotspotSmoothed = l.display?.celsius
        if includeSuggestions {
            let open = config.openSuggestions(detector.learner.suggestions)
            st.suggestions = open.isEmpty ? nil : open
        }
        st.hotspotSource = l.display.map { SensorCatalog.groupNames[$0.group] ?? $0.group }
        st.hotspotTrend = l.trend
        st.hotspotRate = l.rate
        st.displayGroups = displayTemps.values
        st.displayPeaks = displayTemps.peaks
        st.typical = l.snapshot.value(.typical)
        st.activeGroups = displayTemps.active.sorted()
        return try? ThermalJSON.encoder().encode(st)
    }

    /// - Parameter snapshot: `tick.snapshot`, or a full read for a detailed status.
    private func makeStatus(_ tick: TickState, snapshot: SensorSnapshot, includeSensors: Bool) -> ThermalStatus {
        let (profile, entries, hotspot, emergency, now) = (tick.profile, tick.entries, tick.hotspot, tick.emergency, tick.now)
        let mods = entries.map { e -> ActiveModifier in
            var m = activeModifier(e, now: now)
            let why = detector.matches.values.filter { $0.active && $0.modifier == e.modifier.id }.map(\.summary)
            if !why.isEmpty { m.because = why.joined(separator: "; ") }
            var t: [String] = []
            if manualModifiers[e.modifier.id] != nil { t.append("manual") }
            if detector.activeModifiers.contains(e.modifier.id) { t.append("detected") }
            for r in config.effectiveRules where ruleResult?.matching.contains(r.id) == true {
                if case .modifier(let id) = r.action, id == e.modifier.id { t.append("rule:" + r.name) }
            }
            if !t.isEmpty { lastTriggers[e.modifier.id] = t }
            m.triggers = t.isEmpty ? lastTriggers[e.modifier.id] : t
            return m
        }
        func activeModifier(_ e: ModifierTracker.Entry, now: Double) -> ActiveModifier {
            switch e.phase {
            case .active:
                let until = manualModifiers[e.modifier.id].flatMap { $0 } // [String: Double?]: flatten
                return ActiveModifier(id: e.modifier.id, name: e.modifier.name, phase: "active",
                                      remaining: until.map { max(0, $0 - now) })
            case .coolingDown(let since):
                let c = e.modifier.cooldown
                return ActiveModifier(id: e.modifier.id, name: e.modifier.name, phase: "cooling down",
                                      remaining: max(0, c.maxSeconds - (now - since)),
                                      untilBelowCelsius: c.untilBelowCelsius,
                                      minRemaining: max(0, c.minSeconds - (now - since)))
            }
        }

        let fans = (0..<driver.count).map { i -> FanStatus in
            let r = driver.read(i)
            let control: String
            if driver.held.contains(i) { control = "manual" }
            else if lastCommands[i] != .system { control = "unlocking" }
            else { control = "system" }
            let mode = overrides[i] ?? profile.mode(forFan: i)
            return FanStatus(index: i, name: i == 0 ? "Left" : (i == 1 ? "Right" : "Fan \(i + 1)"),
                             actualRPM: r.actual, targetRPM: control == "manual" ? r.target : nil,
                             minRPM: driver.limits[i].min, maxRPM: driver.limits[i].max,
                             control: control, source: (overrides[i] != nil ? "override: " : "") + describe(mode))
        }

        let reason = statusReason(profile: profile, modifiers: mods, emergency: emergency)

        var status = ThermalStatus(time: MonotonicClock.date, profileID: profile.id, profileName: profile.name, modifiers: mods,
                                   overrides: overrides, emergency: emergency, reason: reason, fans: fans,
                                   hotspot: hotspot, groups: snapshot.groupStats,
                                   sensors: includeSensors ? snapshot.readings : [])
        status.workloads = detector.matches.values.sorted { $0.cpuPercent > $1.cpuPercent }
        status.matchingRules = ruleResult?.matching
        status.profileRule = ruleResult?.profileRule?.name
        let ctx = system.context
        let fresh = RuleEngine.userContextFresh(ctx, now: MonotonicClock.date)
        status.conflicts = currentConflicts()
        status.profilePinned = ruleResult?.pinned == true ? true : nil
        status.selfTest = selfTestReport
        status.daemonVersion = ThermalVersion.current
        status.configNotice = configNotice

        status.conditionHolds = Dictionary(config.effectiveRules.map { r in
            (r.id, r.conditions.map { AutomationRule.holds($0, in: ctx, userContextFresh: fresh) })
        }, uniquingKeysWith: { a, _ in a })
        status.defaultProfileID = config.activeProfile
        return status
    }

    /// One line on what drives the fans and why.
    private func statusReason(profile: Profile, modifiers: [ActiveModifier], emergency: Bool) -> String {
        var r = StatusReason(profileName: profile.name)
        r.profileRule = ruleResult?.profileRule?.name
        r.hasOverrides = !overrides.isEmpty
        r.modifiers = modifiers
        r.emergency = emergency
        r.unlocking = driver.isUnlocking
        r.transitionNote = transitionNote
        r.noFans = driver.limits.isEmpty
        return r.text
    }

    func describe(_ mode: FanMode) -> String {
        switch mode {
        case .system: return "macOS"
        case .fixed(let p): return "fixed \(Int(p.isFinite ? min(max(p, 0), 100) : 0))%"
        case .curve(let c): return "curve on \(c.source.inputs.joined(separator: "+")) (\(c.source.aggregate.rawValue))"
        }
    }

    func currentConflicts() -> [String]? {
        var c = conflictTools
        if driver.overwrittenRecently { c.append("another program is changing the fan speeds") }
        if driver.unlockBlocked { c.append("fans refused manual mode; macOS keeps them for a few minutes") }
        return c.isEmpty ? nil : c
    }
}
