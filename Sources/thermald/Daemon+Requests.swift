// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SMCKit
import ThermalCore

// Requests from clients (fanctl, the app), already authorized by the XPC layer.

extension Daemon {
    func handle(_ request: ThermalRequest) throws -> Data? {
        defer { statusCache = nil } // a change must show in the next status at once
        let now = MonotonicClock.now
        switch request {
        case .setProfile(let id):
            guard config.profile(id) != nil else { throw DaemonError("unknown profile '\(id)'") }
            var changed = config
            changed.activeProfile = id
            try save(changed)
            config = changed
            ruleEngine.userPickedProfile()
            Log.info("profile → \(id)")
        case .setFanOverride(let fan, let mode):
            guard fan >= 0 && fan < driver.count else { throw DaemonError("no fan \(fan)") }
            do { overrides[fan] = try mode?.validated() } catch { throw DaemonError("\(error)") }
            controllers[fan].reset()
            Log.info("fan \(fan) override → \(mode.map(describe) ?? "cleared")")
        case .clearOverrides:
            overrides.removeAll()
            Log.info("overrides cleared")
        case .boost(let seconds):
            try Self.checkDuration(seconds)
            if let seconds { manualModifiers[BuiltIn.boost.id] = .some(now + seconds) }
            else { manualModifiers[BuiltIn.boost.id] = nil }
            Log.info("boost → \(seconds.map { "\(Int($0)) s" } ?? "off")")
        case .setModifier(let id, let on, let seconds):
            try Self.checkDuration(seconds)
            guard config.modifier(id) != nil else { throw DaemonError("unknown modifier '\(id)'") }
            if on { manualModifiers[id] = .some(seconds.map { now + $0 }) } else { manualModifiers[id] = nil }
            Log.info("modifier \(id) → \(on ? "on" : "off")\(seconds.map { " for \(Int($0)) s" } ?? "")")
        case .getConfig:
            return try ThermalJSON.encoder(pretty: true).encode(config)
        case .setUserContext(let user):
            system.setUser(user)
        case .runSelfTest:
            try startSelfTest(automatic: false)
        case .putConfig(let sent):
            let new: ThermalConfig
            do { new = try sent.validated() } catch { throw DaemonError("config rejected: \(error)") }
            if new != sent { Log.notice("config: out-of-range values were clamped") }
            try save(new)
            config = new
            configNotice = nil // the user has seen and replaced it
            controlPlan = sensors.plan(for: config.sensorNeed(overrides: Array(overrides.values)))
            Log.info("config replaced (\(new.profiles.count) profiles, \(new.modifiers.count) modifiers)")
        }
        tick()
        if let e = manualSaveError {
            throw DaemonError("applied, but it could not be saved (\(e)), so it won't survive a daemon restart")
        }
        return nil
    }

    /// Saves before applying, so a reported success is also on disk.
    private func save(_ new: ThermalConfig) throws {
        do { try ConfigStore.save(new) } catch {
            Log.error("config: saving failed: \(error)")
            throw DaemonError("could not save the settings (\(error.localizedDescription)); nothing was changed")
        }
    }
}
