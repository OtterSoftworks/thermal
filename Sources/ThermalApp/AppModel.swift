// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Observation
import ServiceManagement
import SwiftUI
import ThermalCore

/// What the menu bar label shows.
enum LabelStyle: String, CaseIterable, Identifiable {
    case icon, temperature, rpm, both
    var id: String { rawValue }
    var title: String {
        switch self {
        case .icon: "Icon only"
        case .temperature: "Icon + temperature"
        case .rpm: "Icon + fan speed"
        case .both: "Icon + temperature + fan speed"
        }
    }
}

/// Time ranges for the history charts (the daemon keeps 24 h).
enum HistoryRange: Double, CaseIterable, Identifiable {
    case tenMinutes = 600, hour = 3600, sixHours = 21600, day = 86400
    var id: Double { rawValue }
    var title: String {
        switch self {
        case .tenMinutes: "10 min"
        case .hour: "1 h"
        case .sixHours: "6 h"
        case .day: "24 h"
        }
    }

    /// How often to refetch while visible: about once per new point.
    var refresh: Double { max(5, rawValue / 240) }
}

/// Which temperature the menu bar label shows.
enum LabelTemperature: String, CaseIterable, Identifiable {
    case hottest, cpu, gpu
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hottest: "Hottest (CPU or GPU)"
        case .cpu: "CPU average"
        case .gpu: "GPU average"
        }
    }
}

struct HistoryPoint: Identifiable {
    let id = UUID()
    let time: Date
    let hotspot: Double
    /// Smoothed category averages (held while gated).
    let cpu: Double?
    let gpu: Double?
    let rpm: [Double]
}

/// App state, push subscription and polling.
///
/// Follows the performance budget (docs/DESIGN.md §10). With the menu and window closed the
/// app does no polling at all: the daemon pushes a small summary only when something visible
/// changes (±1 °C, ±100 rpm, fans on/off, emergency, boost, profile). Open menu or visible
/// window → full status every 1 s. Full sensor detail only while the Sensors page is on
/// screen. History comes from the daemon (24 h), fetched while the Overview is on screen.
@MainActor @Observable
final class AppModel {
    private(set) var status: ThermalStatus?
    /// Fan RPM ranges by index. Kept apart from `status` (which changes every poll) so views that
    /// only need the range, like the curve editor's rpm hints, don't redraw every second.
    private(set) var fanRanges: [Int: ClosedRange<Double>] = [:]
    private(set) var detail: ThermalStatus?
    private(set) var config: ThermalConfig?
    private(set) var error: String?
    private(set) var history: [HistoryPoint] = []
    private(set) var historyEvents: [HistoryEvent] = []
    private(set) var historySummary: HistorySummary?
    var historyRange: HistoryRange = .tenMinutes { didSet { if historyRange != oldValue { lastHistory = .distantPast; restartLoop() } } }
    var overviewVisible = false { didSet { if overviewVisible != oldValue { lastHistory = .distantPast; restartLoop() } } }

    /// What the menu bar label shows. Kept separate from `status` and only assigned when it
    /// changes: re-rendering the status item makes AppKit re-layout it, which was the app's
    /// main idle cost (~1 % CPU when the label read `status` directly).
    private(set) var summary: ThermalSummary?
    /// The window's universal search (sidebar); pages filter by it.
    var search = ""
    /// The window's selected page (also set by thermal://open/<page>).
    var page: Page = .overview
    @ObservationIgnored let notifier = Notifier()
    @ObservationIgnored private var subscribed = false

    private(set) var labelSymbol = "fan.slash"
    private(set) var labelText = ""
    /// What VoiceOver reads for the menu bar item (the label itself is terse: "52°↑ 1.8k").
    private(set) var labelAccessibility = "Thermal"
    /// Values currently shown in the label, for display hysteresis.
    @ObservationIgnored private var shownTemp: Double?
    @ObservationIgnored private var shownRPM: Double?
    @ObservationIgnored private var shownTrend: Trend?
    @ObservationIgnored private var shownAt = Date.distantPast

    var menuOpen = false { didSet { if menuOpen != oldValue { restartLoop() } } }
    var windowVisible = false {
        didSet {
            guard windowVisible != oldValue else { return }
            if !windowVisible { history.removeAll(keepingCapacity: false); historyEvents.removeAll() }
            restartLoop()
        }
    }

    var sensorsVisible = false { didSet { if sensorsVisible != oldValue { restartLoop() } } }

    @ObservationIgnored @AppStorage("labelStyle") var labelStyleRaw = LabelStyle.temperature.rawValue
    /// Defaults to the region's unit (°F in the US) until the user picks one.
    @ObservationIgnored @AppStorage("fahrenheit") var fahrenheit = Locale.current.measurementSystem == .us
    @ObservationIgnored @AppStorage("labelTemperature") var labelTemperatureRaw = LabelTemperature.hottest.rawValue

    var labelTemperature: LabelTemperature {
        get { access(keyPath: \.labelTemperatureRaw); return LabelTemperature(rawValue: labelTemperatureRaw) ?? .hottest }
        set { withMutation(keyPath: \.labelTemperatureRaw) { labelTemperatureRaw = newValue.rawValue }; updateLabel(force: true) }
    }

    @ObservationIgnored private let client = DaemonClient()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var lastDetail = Date.distantPast
    @ObservationIgnored private var lastHistory = Date.distantPast
    @ObservationIgnored private var lastConfigFetch = Date.distantPast
    @ObservationIgnored private var failedPolls = 0

    var labelStyle: LabelStyle {
        get { access(keyPath: \.labelStyleRaw); return LabelStyle(rawValue: labelStyleRaw) ?? .temperature }
        set { withMutation(keyPath: \.labelStyleRaw) { labelStyleRaw = newValue.rawValue }; updateLabel(force: true); restartLoop() }
    }

    var useFahrenheit: Bool {
        get { access(keyPath: \.fahrenheit); return fahrenheit }
        set { withMutation(keyPath: \.fahrenheit) { fahrenheit = newValue }; updateLabel(force: true) }
    }

    init() {
        client.onSummary = { [weak self] s in
            Task { @MainActor in self?.receive(s) }
        }
        client.onDisconnect = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.subscribed = false
                self.restartLoop()
            }
        }
        restartLoop()
        contextObserver = ContextObserver(watchesApps: { [weak self] in
            (self?.config?.effectiveRules ?? []).contains { r in
                r.enabled && r.conditions.contains { c in
                    switch c {
                    case .appRunning, .appFrontmost: return true
                    default: return false
                    }
                }
            }
        }) { [weak self] context in
            guard let self else { return }
            Task { try? await self.client.perform(.setUserContext(context)) }
        }
    }

    /// Reports apps, calls and displays to the daemon for automation rules (event-driven).
    @ObservationIgnored private var contextObserver: ContextObserver?

    private func receive(_ s: ThermalSummary) {
        summary = s
        notifier.handle(s)
        error = nil
        updateLabel()
    }

    // MARK: Polling

    /// Restarting refreshes immediately (e.g. when the menu opens). While nothing is visible the
    /// loop only makes sure the push subscription exists, then ends; if the daemon is not
    /// reachable it retries every 10 s.
    private func restartLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.menuOpen || self.windowVisible {
                    await self.refresh()
                    try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(300))
                } else {
                    if !self.subscribed { await self.subscribe() }
                    if self.subscribed { return } // pushes drive the label from here on
                    try? await Task.sleep(for: .seconds(10), tolerance: .seconds(2))
                }
            }
        }
    }

    private func subscribe() async {
        do {
            let s = try await client.subscribe()
            subscribed = true
            receive(s)
            contextObserver?.resend() // the daemon may have restarted and forgotten it
            if config == nil { config = try? await client.config() }
        } catch {
            status = nil
            summary = nil
            self.error = error.localizedDescription
            updateLabel(force: true)
        }
    }

    /// Full sensor list once (for pickers), without turning on the Sensors page polling.
    func loadDetailOnce() async {
        guard detail == nil || Date().timeIntervalSince(lastDetail) > 10 else { return }
        if let d = try? await client.status(detail: true) {
            detail = d
            lastDetail = Date()
        }
    }

    func refresh() async {
        do {
            let st = try await client.status(detail: false)
            status = st
            let ranges = Dictionary(st.fans.filter { $0.maxRPM > $0.minRPM }.map { ($0.index, $0.minRPM...$0.maxRPM) },
                                    uniquingKeysWith: { a, _ in a })
            if ranges != fanRanges { fanRanges = ranges }
            var s = ThermalSummary(st)
            s.pressure = summary?.pressure
            s.autoModifiers = summary?.autoModifiers
            summary = s
            error = nil
            if config == nil || (windowVisible && Date().timeIntervalSince(lastConfigFetch) >= 10) {
                lastConfigFetch = Date()
                if let fresh = try? await client.config(), fresh != config { config = fresh } // fanctl edits show up
            }
            if windowVisible, overviewVisible, Date().timeIntervalSince(lastHistory) >= historyRange.refresh - 0.3 {
                lastHistory = Date()
                if let h = try? await client.history(seconds: historyRange.rawValue, maxPoints: 240) {
                    history = h.samples.map { s in
                        HistoryPoint(time: Date(timeIntervalSinceReferenceDate: s.time), hotspot: s.hotspot ?? 0,
                                     cpu: s.cpu, gpu: s.gpu, rpm: s.rpm)
                    }
                    if h.events != historyEvents { historyEvents = h.events }
                    historySummary = h.summary
                }
            }
            failedPolls = 0
            if sensorsVisible, Date().timeIntervalSince(lastDetail) >= 2,
               let d = try? await client.status(detail: true) { // a failed detail read keeps the page
                detail = d
                lastDetail = Date()
            }
        } catch {
            // One failed poll (daemon busy or restarting) keeps the last status, so open pages and
            // unsaved edits survive; only a lasting failure shows "unavailable".
            failedPolls += 1
            self.error = error.localizedDescription
            if failedPolls >= 3 {
                status = nil
                summary = nil
            }
        }
        updateLabel()
    }

    /// Updates the label only for meaningful changes: each status item redraw costs ~14 ms of
    /// CPU, and the hotspot is spiky. Measured: label redraw on every poll ≈ 0.48 % CPU;
    /// icon-only ≈ 0.01 %. Temperature moves ≥ 2 °C, RPM ≥ 300, fans starting/stopping,
    /// emergency and boost update immediately; otherwise at most every 15 s.
    private func updateLabel(force: Bool = false) {
        let sm = summary
        let symbol: String
        if let sm {
            symbol = sm.emergency ? "exclamationmark.triangle.fill" : sm.boosting ? "fan.fill" : "fan"
        } else {
            symbol = "fan.slash"
        }

        let hot: Double? = switch labelTemperature {
        case .hottest: sm?.hotspot
        case .cpu: sm?.cpu ?? sm?.hotspot
        case .gpu: sm?.gpu ?? sm?.hotspot
        }
        let rpm = sm?.maxRPM
        let stale = Date().timeIntervalSince(shownAt) >= 15
        let tempMoved = abs((hot ?? -100) - (shownTemp ?? -100)) >= 2
        let rpmMoved = abs((rpm ?? -1000) - (shownRPM ?? -1000)) >= 300 || ((rpm ?? 0) < 1) != ((shownRPM ?? 0) < 1)
        let style = labelStyle
        let showsTemp = style == .temperature || style == .both
        let showsRPM = style == .rpm || style == .both
        let wanted = force || stale || symbol != labelSymbol || (showsTemp && sm?.trend != shownTrend) || (showsTemp && tempMoved) || (showsRPM && rpmMoved)

        if symbol != labelSymbol { labelSymbol = symbol }
        guard wanted else { return }
        var parts: [String] = []
        if showsTemp { parts.append(temp(hot, unit: false) + (sm?.trend?.arrow ?? "")) }
        if showsRPM { parts.append(rpm.map { $0 < 1 ? "off" : String(format: "%.1fk", $0 / 1000) } ?? "–") }
        let text = parts.joined(separator: " ")
        shownTemp = hot
        shownRPM = rpm
        shownTrend = sm?.trend
        shownAt = Date()
        if text != labelText { labelText = text }
        var spoken = ["Thermal"]
        if let hot { spoken.append("\(temp(hot))\(sm?.trend.map { ", \($0.rawValue)" } ?? "")") }
        if let rpm { spoken.append(rpm < 1 ? "fans off" : "fans \(Int(rpm)) rpm") }
        if hot == nil && rpm == nil { spoken.append("no readings") }
        let a11y = spoken.joined(separator: ", ")
        if a11y != labelAccessibility { labelAccessibility = a11y }
    }

    // MARK: Actions

    private func send(_ request: ThermalRequest, reloadConfig: Bool = false) {
        Task {
            do {
                try await client.perform(request)
                if reloadConfig { config = try? await client.config() }
                await refresh()
            } catch {
                report(error)
            }
        }
    }

    /// The last failed action (e.g. "not authorized", unknown profile), shown as a banner for a
    /// while. Separate from `error`, which is about the connection and is cleared by every poll.
    private(set) var actionError: String?
    @ObservationIgnored private var actionErrorClear: Task<Void, Never>?

    func report(_ error: Error) { report(message: (error as? DaemonError)?.message ?? error.localizedDescription) }

    func report(message: String) {
        actionError = message
        actionErrorClear?.cancel()
        actionErrorClear = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.actionError = nil
        }
    }

    func dismissActionError() { actionError = nil }

    // MARK: Unsaved edits

    /// The editor with unsaved changes (its selection key and the item's name), if any.
    private(set) var unsavedEdit: (key: String, name: String)?
    /// Navigation waiting for "Discard changes?" to be answered.
    private(set) var pendingNavigation: (() -> Void)?

    func setUnsaved(key: String, name: String, dirty: Bool) {
        if dirty { unsavedEdit = (key, name) } else if unsavedEdit?.key == key { unsavedEdit = nil }
    }

    /// Runs `go` (a selection or page change) at once, or after the user agrees to discard
    /// the open editor's unsaved changes.
    func navigate(_ go: @escaping () -> Void) {
        if unsavedEdit == nil { go() } else { pendingNavigation = go }
    }

    func resolvePendingNavigation(discard: Bool) {
        let go = pendingNavigation
        pendingNavigation = nil
        guard discard else { return }
        unsavedEdit = nil
        go?()
    }

    func setProfile(_ id: String) { send(.setProfile(id: id), reloadConfig: true) }
    func runSelfTest() { send(.runSelfTest) }
    func boost(seconds: Double?) { send(.boost(seconds: seconds)) }
    func setModifier(_ id: String, on: Bool, seconds: Double? = nil) { send(.setModifier(id: id, on: on, seconds: seconds)) }
    /// Pins one fan, or both while they are locked together.
    func setFan(_ index: Int, mode: FanMode?) {
        let targets = fansLocked ? (status?.fans.map(\.index) ?? [index]) : [index]
        Task {
            do {
                for i in targets { try await client.perform(.setFanOverride(fan: i, mode: mode)) }
                await refresh()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Fans are "locked together" when the active profile has one setting for all fans.
    var fansLocked: Bool { (activeProfile?.fans.count ?? 1) <= 1 }

    /// Unlock: the active profile gets one (identical) setting per fan, editable separately.
    /// Lock: all fans use the first fan's setting. Manual pins follow the new state.
    func setFansLocked(_ locked: Bool) {
        guard let id = activeProfile?.id else { return }
        let count = max(status?.fans.count ?? 2, 1)
        Task {
            do {
                try await updateConfig { c in
                    guard let i = c.profiles.firstIndex(where: { $0.id == id }) else { return }
                    let p = c.profiles[i]
                    c.profiles[i].fans = locked ? [p.mode(forFan: 0)] : (0..<count).map { p.mode(forFan: $0) }
                }
                if locked, let pin = status?.overrides[0] ?? status?.overrides.values.first {
                    for f in status?.fans ?? [] { try await client.perform(.setFanOverride(fan: f.index, mode: pin)) }
                    await refresh()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func clearOverrides() { send(.clearOverrides) }

    /// Replaces the daemon's config (profiles, modifiers, safety). Throws the daemon's message.
    private func saveConfig(_ new: ThermalConfig) async throws {
        try await client.perform(.putConfig(new))
        config = try await client.config()
        contextObserver?.resend() // rules may now watch (or stop watching) apps
        await refresh()
    }

    /// Applies `change` to the daemon's *current* config and saves it. Fetching first means
    /// edits made meanwhile with fanctl (or another window) are kept, not overwritten.
    func updateConfig(_ change: (inout ThermalConfig) -> Void) async throws {
        var c = try await client.config()
        change(&c)
        try await saveConfig(c)
    }

    // MARK: Derived state

    var activeProfile: Profile? {
        guard let config, let status else { return nil }
        return config.profile(status.profileID)
    }

    /// "cooling down until < 60 °C or 1m55s" in the user's units.
    func phaseText(_ m: ActiveModifier) -> String {
        m.phaseText(temperature: { self.temp($0) }, duration: formatDuration)
    }

    /// Modifiers in effect now, as the daemon applies them: a cooling-down one has its cap lifted.
    func modifiersInEffect(excluding id: String? = nil) -> [Modifier] {
        (status?.modifiers ?? []).filter { $0.id != id }.compactMap { a in
            guard var m = config?.modifier(a.id) else { return nil }
            if a.phase == "cooling down" { m.maxPercent = nil }
            return m
        }
    }

    /// Switched on by hand (what the menu check mark and the switch control). A modifier that
    /// detection or a rule holds on is shown as "auto" instead: switching it off by hand would
    /// do nothing while its trigger lasts.
    func isModifierOn(_ id: String) -> Bool {
        guard let m = status?.modifiers.first(where: { $0.id == id && $0.phase == "active" }) else { return false }
        return m.triggers.map { $0.contains("manual") } ?? true
    }

    /// On because of detection or a rule (not by hand).
    func isModifierAuto(_ id: String) -> Bool {
        guard let m = status?.modifiers.first(where: { $0.id == id && $0.phase == "active" }) else { return false }
        return m.triggers?.contains { $0 != "manual" } ?? false
    }

    var boostRemaining: Double? {
        status?.modifiers.first { $0.id == BuiltIn.boost.id && $0.phase == "active" }?.remaining
    }

    // MARK: Formatting

    var tempUnit: String { useFahrenheit ? "°F" : "°C" }

    /// A temperature in the user's unit, as a number (charts).
    func displayTemp(_ celsius: Double) -> Double { useFahrenheit ? celsius * 9 / 5 + 32 : celsius }

    func temp(_ celsius: Double?, unit: Bool = true) -> String {
        guard let c = celsius else { return "–" }
        return displayTemp(c).formatted(.number.precision(.fractionLength(0))) + (unit ? tempUnit : "°")
    }

    /// A temperature difference (offset, hysteresis, rate) in the user's unit: "8 °C" / "14 °F".
    func tempDelta(_ celsius: Double, decimals: Int = 0) -> String {
        let v = useFahrenheit ? celsius * 9 / 5 : celsius
        return v.formatted(.number.precision(.fractionLength(0...decimals))) + " " + tempUnit
    }

    // MARK: Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                report(message: "Launch at login: \(error.localizedDescription)")
            }
        }
    }
}

func rpmText(_ rpm: Double) -> String {
    rpm < 1 ? "Off" : "\(Int(rpm.rounded())) rpm"
}

func fanFraction(_ f: FanStatus) -> Double {
    guard f.maxRPM > f.minRPM, f.actualRPM > 0 else { return 0 }
    return min(max((f.actualRPM - f.minRPM) / (f.maxRPM - f.minRPM), 0.02), 1)
}
