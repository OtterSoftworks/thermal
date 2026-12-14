// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SMCKit
import ThermalCore

// Pushing summaries to subscribed menu bar apps.

extension Daemon {
    /// Push targets are open to every local user. The limit is per user, so no one can take
    /// the slots of another; a user's 5th subscription replaces their oldest (the app needs
    /// one per session, so a stale one is the likely victim). Total = 4 × users logged in.
    static let maxSubscribersPerUser = 4

    func addSubscriber(_ connection: NSXPCConnection) -> Data? {
        let id = ObjectIdentifier(connection)
        if subscribers[id] == nil {
            let uid = connection.effectiveUserIdentifier
            let mine = subscriberOrder.filter { subscribers[$0]?.effectiveUserIdentifier == uid }
            if mine.count >= Self.maxSubscribersPerUser, let oldest = mine.first {
                // No log line: a client looping subscriptions must not be able to fill the log.
                subscribers[oldest]?.invalidate()
                subscribers[oldest] = nil
                subscriberOrder.removeAll { $0 == oldest }
            }
            subscriberOrder.append(id)
        }
        subscribers[id] = connection
        lastPushed = nil // make sure the next change reaches the new subscriber
        let summary = currentSummary()
        return summary.flatMap { try? ThermalJSON.encoder().encode($0) }
    }

    func removeSubscriber(_ id: ObjectIdentifier) {
        subscribers[id] = nil
        subscriberOrder.removeAll { $0 == id }
    }

    private func currentSummary() -> ThermalSummary? {
        guard let l = last else { return nil }
        let maxRPM = tickRPM.max() ?? 0
        var s = ThermalSummary(hotspot: l.display?.celsius ?? l.hotspot,
                               hotspotSource: l.display.map { SensorCatalog.groupNames[$0.group] ?? $0.group },
                               trend: l.trend,
                               maxRPM: maxRPM, emergency: l.emergency,
                               boosting: l.entries.contains { $0.modifier.id == BuiltIn.boost.id },
                               profileID: l.profile.id)
        s.pressure = system.context.thermalPressure
        let auto = detector.activeModifiers.union(ruleResult?.modifiers ?? [])
        s.autoModifiers = l.entries.filter { e in
            if case .active = e.phase { return auto.contains(e.modifier.id) && manualModifiers[e.modifier.id] == nil }
            return false
        }.map(\.modifier.name).sorted()
        s.profileRule = ruleResult?.profileRule?.name
        if let r = selfTestReport, r.passed == false {
            s.selfTestFailure = r.firstFailure.map { "\($0.name): \($0.detail)" }
        }
        s.conflicts = currentConflicts()
        s.daemonVersion = ThermalVersion.current
        s.configNotice = configNotice
        s.cpu = displayTemps.values["cpu"]
        s.gpu = displayTemps.values["gpu"]
        return s
    }

    /// Sends the summary only when it changed meaningfully (and only if anyone listens).
    func publishSummary() {
        guard !subscribers.isEmpty, let summary = currentSummary(),
              summary.differsMeaningfully(from: lastPushed),
              let data = try? ThermalJSON.encoder().encode(summary) else { return }
        lastPushed = summary
        for connection in subscribers.values {
            (connection.remoteObjectProxyWithErrorHandler { _ in } as? ThermalClientXPC)?.summaryChanged(data)
        }
    }
}
