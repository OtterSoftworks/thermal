// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SMCKit
import ThermalCore

// 24 h history: recording, saving, serving.

extension Daemon {
    func recordHistory(profile: Profile, entries: [ModifierTracker.Entry], emergency: Bool, now: Double, hottest: Double?) {
        history.record(HistorySample(time: now, cpu: displayTemps.values["cpu"], gpu: displayTemps.values["gpu"],
                                     hotspot: hottest, rpm: tickRPM))
        func event(_ kind: String, _ text: String) { history.event(HistoryEvent(time: now, kind: kind, text: text)) }
        if profile.id != historyProfile {
            if historyProfile != nil {
                event("profile", profile.name + (ruleResult?.profileRule.map { " (rule: \($0.name))" } ?? ""))
            }
            historyProfile = profile.id
        }
        var phases: [String: String] = [:]
        for e in entries {
            if case .active = e.phase { phases[e.modifier.id] = "active" } else { phases[e.modifier.id] = "cooling" }
        }
        for (id, phase) in phases where historyPhases[id] != phase {
            let name = config.modifier(id)?.name ?? id
            if phase == "active" {
                let why = detector.matches.values.filter { $0.active && $0.modifier == id }.map(\.summary)
                let origin = manualModifiers[id] != nil ? "by hand" : why.isEmpty ? "by a rule" : why.joined(separator: "; ")
                event("modifier", "\(name) on (\(origin))")
            } else {
                event("modifier", "\(name) cooling down")
            }
        }
        for id in historyPhases.keys where phases[id] == nil {
            event("modifier", "\(config.modifier(id)?.name ?? id) off")
        }
        historyPhases = phases
        if emergency != historyEmergency {
            event("emergency", emergency ? "Emergency cooling: all fans to max" : "Emergency over")
            historyEmergency = emergency
        }
        if now - historySavedAt >= 600 { saveHistory() }
    }

    func saveHistory() {
        history.flush()
        historySavedAt = MonotonicClock.now
        do {
            try ThermalJSON.encoder().encode(history).write(to: Self.historyURL, options: .atomic)
        } catch {
            Log.error("history: saving failed: \(error)")
        }
    }

    func historyData(seconds: Double, maxPoints: Int) -> Data? {
        let seconds = seconds.isFinite ? min(max(seconds, 60), HistoryStore.span) : HistoryStore.span
        let maxPoints = min(max(maxPoints, 10), 2000)
        let tick = last?.now ?? 0
        if let c = historyCache, c.tick == tick, c.seconds == seconds, c.maxPoints == maxPoints { return c.data }
        let since = MonotonicClock.now - seconds
        var h = history
        h.flush() // include the bucket in progress
        let samples = h.query(since: since, maxPoints: maxPoints)
        let reply = HistoryReply(samples: samples, events: h.events(since: since), summary: HistorySummary(samples))
        guard let data = try? ThermalJSON.encoder().encode(reply) else { return nil }
        historyCache = (tick, seconds, maxPoints, data)
        return data
    }
}
