import Foundation
import SMCKit
import ThermalCore

/// The control loop. Everything runs on the main queue.
///
/// Built to be invisible in Activity Monitor (docs/DESIGN.md §10):
/// - each tick reads only the sensors the config needs (`controlPlan`, ~38 SMC keys),
/// - ticks every 3 s while macOS has the fans and temperatures are far from any curve,
///   1 s otherwise, with timer leeway so wakeups coalesce,
/// - status is built only when a client asks; the full 310-sensor read only on request.
final class Daemon {
    static let activeInterval = 1.0
    static let idleInterval = 3.0
    // Engage delay, release grace and ramp-down rate live in config.timing (Timing).
    private let driver: FanDriver
    private let sensors: SensorReader
    private(set) var config: ThermalConfig

    private var controllers: [FanControlState]
    /// Controllers for fans whose mode is "system" while another fan is manual (mixed state).
    private var fallbackControllers: [FanControlState]
    private var emergency = EmergencyGuard()
    private var tracker = ModifierTracker()

    private var overrides: [Int: FanMode] = [:]
    /// Manually switched modifiers: id → expiry (reference-date seconds), or nil for "until off".
    private var manualModifiers: [String: Double?] = [:]

    private var lastCommands: [FanCommand]
    private var retrying = false
    private var suspended = false
    private var timer: DispatchSourceTimer?
    private var interval = Daemon.activeInterval
    private var controlPlan: SensorReader.Plan

    /// Inputs of the last tick, kept so status is only assembled when a client asks.
    private struct TickState {
        let snapshot: SensorSnapshot
        let profile: Profile
        let entries: [ModifierTracker.Entry]
        let hotspot: Double?
        let display: (celsius: Double, group: String)?
        let trend: Trend
        let rate: Double?
        let emergency: Bool
        let now: Double
    }

    /// Per-group smoothed maxima for display. The P-cluster summary bursts by 20–30 °C when a
    /// single core spikes; showing the raw max made the label jump 49 → 76 → 49 °C. Smoothing
    /// per group keeps the shown value *and* its named source stable.
    private var displayTemps = DisplayTemperatures()
    private var rampDown = RampDownLimiter()
    private var last: TickState?

    /// Subscribed clients (menu bar apps) and the summary they were last sent.
    private var subscribers: [ObjectIdentifier: NSXPCConnection] = [:]
    private var lastPushed: ThermalSummary?
    private var wantSince: Double?
    private var idleSince: Double?
    /// Extra status text for the engage delay / release grace.
    private var transitionNote: String?
    private var detailCache: (time: Double, snapshot: SensorSnapshot)?
    private var sensorHold = SensorHold()

    /// Curve used for fans in "system" mode when modifiers or a mixed state require control.
    private let fallback: Curve = {
        guard case .curve(let c) = BuiltIn.balanced.mode(forFan: 0) else { fatalError("balanced must be a curve") }
        return c
    }()

    init() throws {
        driver = try FanDriver()
        sensors = try SensorReader()
        config = ConfigStore.load()
        controllers = Array(repeating: FanControlState(), count: driver.count)
        fallbackControllers = controllers
        lastCommands = Array(repeating: .system, count: driver.count)
        controlPlan = sensors.plan(for: config.sensorNeed)
        Log.info("sensors: \(sensors.keys.count) SMC temperature keys; control reads \(controlPlan.smcKeyCount)\(controlPlan.readsHID ? " + HID" : "")")
        Log.info("fans: \(driver.count) — " + driver.limits.enumerated().map { "fan \($0.offset) \(Int($0.element.min))–\(Int($0.element.max)) RPM" }.joined(separator: ", "))
    }

    // MARK: Lifecycle

    func start() {
        // Clean slate: a previous instance may have crashed while holding the fans.
        driver.releaseAll(reason: "startup")
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        reschedule(Daemon.activeInterval, immediately: true)
        t.resume()
        Log.info("started; profile '\(config.activeProfile)'")
    }

    func shutdown(reason: String) {
        timer?.cancel()
        driver.releaseAll(reason: reason)
    }

    func willSleep() {
        suspended = true
        driver.releaseAll(reason: "system sleep")
        for i in controllers.indices { controllers[i].reset(); fallbackControllers[i].reset() }
    }

    func didWake() {
        Log.info("system woke; resuming control")
        suspended = false
        tick()
    }

    /// Leeway of 10 % lets macOS coalesce our wakeups with other timers.
    private func reschedule(_ seconds: Double, immediately: Bool = false) {
        interval = seconds
        timer?.schedule(deadline: .now() + (immediately ? 0 : seconds), repeating: seconds,
                        leeway: .milliseconds(Int(seconds * 100)))
    }

    // MARK: Control loop

    private func tick() {
        guard !suspended else { return }
        let now = Date().timeIntervalSinceReferenceDate
        let snapshot = sensors.read(controlPlan)
        let temperature: (SensorSource) -> Double? = { snapshot.value($0) }

        // Expire timed manual modifiers, then update the stack (including cooldowns).
        manualModifiers = manualModifiers.filter { _, until in until.map { $0 > now } ?? true }
        let entries = tracker.update(triggered: Set(manualModifiers.keys), modifiers: config.modifiers,
                                     temperature: temperature, now: now)
        let effect = ModifierEffect.combine(entries.map(\.modifier))

        let hotspot = snapshot.value(config.safety.source)
        let inEmergency = emergency.update(temperature: hotspot, safety: config.safety)
        let profile = config.profile(config.activeProfile) ?? BuiltIn.balanced

        var commands = (0..<driver.count).map { i in
            controllers[i].step(mode: overrides[i] ?? profile.mode(forFan: i), effect: effect,
                                fallback: fallback, temperature: temperature, now: now)
        }

        // Mixed state: once any fan is manual, Ftst is set and macOS no longer manages the
        // others reliably, so fans meant for "system" follow the fallback curve instead.
        var mixedFallback = Curve(points: fallback.points, below: .minimum)
        mixedFallback.source = fallback.source
        if commands.contains(where: { $0 != .system }) {
            for i in commands.indices where commands[i] == .system {
                commands[i] = fallbackControllers[i].step(mode: .curve(mixedFallback), effect: effect,
                                                          fallback: fallback, temperature: temperature, now: now)
            }
        } else {
            for i in fallbackControllers.indices { fallbackControllers[i].reset() }
        }

        let wasEmergency = last?.emergency ?? false
        applyHandoverDelays(&commands, urgent: inEmergency || !overrides.isEmpty || !entries.isEmpty, now: now)

        if inEmergency {
            if !wasEmergency {
                Log.notice("EMERGENCY: hotspot \(hotspot.map { String(format: "%.1f", $0) } ?? "?") °C ≥ \(config.safety.triggerCelsius) °C; all fans to max")
            }
            commands = Array(repeating: .percent(100), count: driver.count)
        } else if wasEmergency {
            Log.notice("emergency over")
        }
        rampDown.apply(&commands, percentPerSecond: config.effectiveTiming.rampDownPercentPerSecond, now: now)
        if rampDown.isEasing, transitionNote == nil { transitionNote = "easing down" }

        lastCommands = commands
        if driver.apply(commands) { scheduleRetry() }
        displayTemps.update(snapshot, now: now)
        let display = displayTemps.hottest.flatMap { v in displayTemps.hottestGroup.map { (celsius: v, group: $0) } }
        let trend = displayTemps.trend.trend
        last = TickState(snapshot: snapshot, profile: profile, entries: entries, hotspot: hotspot,
                         display: display, trend: trend, rate: displayTemps.trend.rate, emergency: inEmergency, now: now)

        // Adaptive rate: slow down only when nothing is happening and nothing is close.
        let busy = commands.contains { $0 != .system } || inEmergency || !entries.isEmpty || wantSince != nil
            || rampDown.isEasing
            || driver.isUnlocking || isNearThreshold(hotspot: hotspot, profile: profile)
        let next = busy ? Daemon.activeInterval : Daemon.idleInterval
        if next != interval { reschedule(next) }

        publishSummary()
    }

    // MARK: Push to subscribers

    func addSubscriber(_ connection: NSXPCConnection) -> Data? {
        subscribers[ObjectIdentifier(connection)] = connection
        lastPushed = nil // make sure the next change reaches the new subscriber
        let summary = currentSummary()
        return summary.flatMap { try? ThermalJSON.encoder().encode($0) }
    }

    func removeSubscriber(_ connection: NSXPCConnection) {
        subscribers[ObjectIdentifier(connection)] = nil
    }

    private func currentSummary() -> ThermalSummary? {
        guard let l = last else { return nil }
        let maxRPM = (0..<driver.count).map { driver.actualRPM($0) }.max() ?? 0
        return ThermalSummary(hotspot: l.display?.celsius ?? l.hotspot,
                              hotspotSource: l.display.map { SensorCatalog.groupNames[$0.group] ?? $0.group },
                              trend: l.trend,
                              maxRPM: maxRPM, emergency: l.emergency,
                              boosting: l.entries.contains { $0.modifier.id == BuiltIn.boost.id },
                              profileID: l.profile.id)
    }

    /// Sends the summary only when it changed meaningfully (and only if anyone listens).
    private func publishSummary() {
        guard !subscribers.isEmpty, let summary = currentSummary(),
              summary.differsMeaningfully(from: lastPushed),
              let data = try? ThermalJSON.encoder().encode(summary) else { return }
        lastPushed = summary
        for connection in subscribers.values {
            (connection.remoteObjectProxyWithErrorHandler { _ in } as? ThermalClientXPC)?.summaryChanged(data)
        }
    }

    /// Engage delay and release grace (see the constants). `urgent` skips the engage delay.
    private func applyHandoverDelays(_ commands: inout [FanCommand], urgent: Bool, now: Double) {
        let controlling = !driver.held.isEmpty || driver.isUnlocking
        transitionNote = nil
        if commands.contains(where: { $0 != .system }) {
            idleSince = nil
            guard !controlling && !urgent else { wantSince = nil; return }
            let since = wantSince ?? now
            wantSince = since
            if now - since < config.effectiveTiming.engageDelaySeconds {
                transitionNote = String(format: "warming, taking control in %.0f s", config.effectiveTiming.engageDelaySeconds - (now - since))
                commands = Array(repeating: .system, count: commands.count)
            }
        } else {
            wantSince = nil
            guard controlling else { idleSince = nil; return }
            let since = idleSince ?? now
            idleSince = since
            if now - since < config.effectiveTiming.releaseGraceSeconds {
                transitionNote = String(format: "cool, back to macOS in %.0f s", config.effectiveTiming.releaseGraceSeconds - (now - since))
                commands = Array(repeating: .percent(0), count: commands.count)
            } else {
                idleSince = nil
            }
        }
    }

    /// True within 8 °C of the lowest curve start in use, or 15 °C of the safety trigger.
    private func isNearThreshold(hotspot: Double?, profile: Profile) -> Bool {
        guard let t = hotspot else { return false }
        var start = config.safety.triggerCelsius - 15
        for i in 0..<driver.count {
            if case .curve(let c) = overrides[i] ?? profile.mode(forFan: i) { start = min(start, c.startCelsius) }
        }
        return t >= start - 8
    }

    /// While a fan is waiting for manual mode, retry every 100 ms (the unlock takes ~8 s).
    private func scheduleRetry() {
        guard !retrying else { return }
        retrying = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.retrying = false
            guard !self.suspended else { return }
            if self.driver.apply(self.lastCommands) { self.scheduleRetry() }
        }
    }

    // MARK: Requests

    func handle(_ request: ThermalRequest) throws -> Data? {
        let now = Date().timeIntervalSinceReferenceDate
        switch request {
        case .setProfile(let id):
            guard config.profile(id) != nil else { throw DaemonError("unknown profile '\(id)'") }
            config.activeProfile = id
            ConfigStore.save(config)
            Log.info("profile → \(id)")
        case .setFanOverride(let fan, let mode):
            guard fan >= 0 && fan < driver.count else { throw DaemonError("no fan \(fan)") }
            overrides[fan] = mode
            controllers[fan].reset()
            Log.info("fan \(fan) override → \(mode.map(describe) ?? "cleared")")
        case .clearOverrides:
            overrides.removeAll()
            Log.info("overrides cleared")
        case .boost(let seconds):
            if let seconds { manualModifiers[BuiltIn.boost.id] = .some(now + seconds) }
            else { manualModifiers[BuiltIn.boost.id] = nil }
            Log.info("boost → \(seconds.map { "\(Int($0)) s" } ?? "off")")
        case .setModifier(let id, let on, let seconds):
            guard config.modifier(id) != nil else { throw DaemonError("unknown modifier '\(id)'") }
            if on { manualModifiers[id] = .some(seconds.map { now + $0 }) } else { manualModifiers[id] = nil }
            Log.info("modifier \(id) → \(on ? "on" : "off")\(seconds.map { " for \(Int($0)) s" } ?? "")")
        case .getConfig:
            return try ThermalJSON.encoder(pretty: true).encode(config)
        case .putConfig(let new):
            guard !new.profiles.isEmpty, new.profile(new.activeProfile) != nil else {
                throw DaemonError("config must contain its active profile")
            }
            config = new
            controlPlan = sensors.plan(for: config.sensorNeed)
            ConfigStore.save(config)
            Log.info("config replaced (\(new.profiles.count) profiles, \(new.modifiers.count) modifiers)")
        }
        tick()
        return nil
    }

    // MARK: Status

    /// - Parameter detail: include every sensor (a full read, cached for 2 s). Without it the
    ///   status costs only a few fan reads on top of the last tick.
    func statusData(detail: Bool) -> Data? {
        guard let l = last else { return nil }
        var snapshot = l.snapshot
        if detail {
            let now = Date().timeIntervalSinceReferenceDate
            if let c = detailCache, now - c.time < 2 { snapshot = c.snapshot } else {
                snapshot = sensorHold.apply(sensors.read(sensors.fullPlan), now: now)
                detailCache = (now, snapshot)
            }
        }
        var st = makeStatus(snapshot: snapshot, profile: l.profile, entries: l.entries, hotspot: l.hotspot,
                            emergency: l.emergency, now: l.now, includeSensors: detail)
        st.hotspotSmoothed = l.display?.celsius
        st.hotspotSource = l.display.map { SensorCatalog.groupNames[$0.group] ?? $0.group }
        st.hotspotTrend = l.trend
        st.hotspotRate = l.rate
        st.displayGroups = displayTemps.values
        st.displayPeaks = displayTemps.peaks
        st.typical = l.snapshot.value(.typical)
        st.activeGroups = displayTemps.active.sorted()
        return try? ThermalJSON.encoder().encode(st)
    }

    private func makeStatus(snapshot: SensorSnapshot, profile: Profile, entries: [ModifierTracker.Entry],
                            hotspot: Double?, emergency: Bool, now: Double, includeSensors: Bool) -> ThermalStatus {
        let mods = entries.map { e -> ActiveModifier in
            switch e.phase {
            case .active:
                let until = manualModifiers[e.modifier.id] ?? nil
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

        var reason = profile.name
        if !overrides.isEmpty { reason += " + manual override" }
        for m in mods { reason += " + \(m.name)\(m.phase == "active" ? "" : " (cooling down)")" }
        if emergency { reason = "EMERGENCY (\(String(format: "%.0f", hotspot ?? 0)) °C) — \(reason)" }
        if driver.isUnlocking { reason += " · taking control…" }
        if let note = transitionNote { reason += " · \(note)" }

        return ThermalStatus(time: Date(), profileID: profile.id, profileName: profile.name, modifiers: mods,
                             overrides: overrides, emergency: emergency, reason: reason, fans: fans,
                             hotspot: hotspot, groups: snapshot.groupStats,
                             sensors: includeSensors ? snapshot.readings : [])
    }

    private func describe(_ mode: FanMode) -> String {
        switch mode {
        case .system: return "macOS"
        case .fixed(let p): return "fixed \(Int(p))%"
        case .curve(let c): return "curve on \(c.source.inputs.joined(separator: "+")) (\(c.source.aggregate.rawValue))"
        }
    }
}

struct DaemonError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
