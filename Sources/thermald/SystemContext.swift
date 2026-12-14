// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import IOKit
import IOKit.ps
import ThermalCore

/// Keeps the system part of `AutomationContext` current, driven by events where macOS offers
/// them: power source changes (IOPS notification), Low Power Mode and thermal pressure
/// (ProcessInfo notifications). The lid state has no simple event, so it is read every 10 s
/// (one registry property). `onChange` runs on the main queue.
@MainActor
final class SystemContext {
    private(set) var context = AutomationContext()
    var onChange: (() -> Void)?
    private var powerSource: CFRunLoopSource?
    private var lastLidRead = -Double.infinity
    private var tokens: [NSObjectProtocol] = []

    init() {
        refreshPower()
        refreshProcessInfo()
        refreshLid(force: true)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            // Delivered on the main run loop (added below).
            MainActor.assumeIsolated {
                let me = Unmanaged<SystemContext>.fromOpaque(ctx).takeUnretainedValue()
                me.refreshPower()
                me.onChange?()
            }
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
            powerSource = src
        }
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshProcessInfo()
                    self?.onChange?()
                }
            })
        }
    }

    /// Called each tick: updates the clock and (every 10 s) the lid.
    func update(now: Double) -> AutomationContext {
        let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
        context.minuteOfDay = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        refreshLid()
        return context
    }

    func setUser(_ user: UserContext) {
        var u = user
        u.reportedAt = MonotonicClock.date
        context.user = u
    }

    private func refreshPower() {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return }
        let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        context.onBattery = type == kIOPSBatteryPowerValue
        context.batteryPercent = nil
        if let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                      let cur = d[kIOPSCurrentCapacityKey] as? Double, let max = d[kIOPSMaxCapacityKey] as? Double, max > 0 else { continue }
                context.batteryPercent = cur / max * 100
            }
        }
    }

    private func refreshProcessInfo() {
        context.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        context.thermalPressure = ProcessInfo.processInfo.thermalState.rawValue
    }

    private func refreshLid(force: Bool = false) {
        let now = MonotonicClock.now
        guard force || now - lastLidRead >= 10 else { return }
        lastLidRead = now
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        if let v = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool {
            context.lidClosed = v
        }
    }
}
