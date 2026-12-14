// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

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
///
/// Split over Daemon+Status, +History, +Subscribers and +SelfTest; state those extensions use
/// is internal (thermald is a single executable module), the rest stays private.
@MainActor
final class Daemon {
    static let activeInterval = 1.0
    /// 2 s so workload detection (which scans on each tick, ~0.5 ms) reacts within ~4 s.
    static let idleInterval = 2.0
    /// Quiet and at least 15 °C below where any curve starts: nothing can happen within 3 s
    /// that the next tick would miss (a load rise opens the scan gate and drops back to 2 s).
    static let quietInterval = 3.0
    // Engage delay, release grace and ramp-down rate live in config.timing (Timing).
    let driver: FanDriver
    let sensors: SensorReader
    var config: ThermalConfig

    var controllers: [FanControlState]
    /// Controllers for fans whose mode is "system" while another fan is manual (mixed state).
    var fallbackControllers: [FanControlState]
    private var emergency = EmergencyGuard()
    private var tracker = ModifierTracker()

    var overrides: [Int: FanMode] = [:] {
        didSet {
            saveManualState()
            // A pinned curve may use sensors no profile needs.
            controlPlan = sensors.plan(for: config.sensorNeed(overrides: Array(overrides.values)))
        }
    }

    /// Manually switched modifiers: id → expiry (reference-date seconds), or nil for "until off".
    var manualModifiers: [String: Double?] = [:] { didSet { saveManualState() } }
    private var restoringManualState = false
    // 24 h history (see HistoryStore), saved every 10 min, on sleep and on shutdown.
    var history = HistoryStore()
    var historySavedAt = MonotonicClock.now
    var historyProfile: String?
    var historyPhases: [String: String] = [:]
    var historyEmergency = false
    // Other fan tools (process check every 5 min) and foreign writes to our fan targets.
    var conflictTools: [String] = []
    private var conflictCheckedAt = -Double.infinity
    static let historyURL = URL(fileURLWithPath: "/Library/Application Support/Thermal/history.json")
    /// Last known triggers per modifier, so a cooling-down modifier still says what switched it on.
    var lastTriggers: [String: [String]] = [:]

    /// Sensor gaps, handover delays, emergency, self-check and easing (ThermalCore, tested).
    private var pipeline: CommandPipeline
    /// The commands sent to the driver on the last tick.
    var lastCommands: [FanCommand] { pipeline.previous }
    private var retrying = false
    var suspended = false
    /// Running self-check, and the last report (also while running).
    var selfTest: SelfTestRun?
    var selfTestReport: SelfTestReport?
    private var timer: DispatchSourceTimer?
    private var interval = Daemon.activeInterval
    var controlPlan: SensorReader.Plan

    /// Inputs of the last tick, kept so status is only assembled when a client asks.
    struct TickState {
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
    var displayTemps = DisplayTemperatures()
    private let processes = ProcessSampler()
    var detector = WorkloadDetector()
    private var lastScan = -Double.infinity
    private var scanning = false
    private var scanGate = ScanGate()
    let system = SystemContext()
    var ruleEngine = RuleEngine()
    var ruleResult: RuleEngine.Result?
    var last: TickState?

    /// Subscribed clients (menu bar apps) and the summary they were last sent.
    var subscribers: [ObjectIdentifier: NSXPCConnection] = [:]
    /// Subscription order, oldest first (for evicting a user's oldest subscription).
    var subscriberOrder: [ObjectIdentifier] = []
    var lastPushed: ThermalSummary?
    /// Encoded replies reused until the next tick (status without sensors, history), so
    /// repeated requests cost nothing.
    var statusCache: (tick: Double, suggestions: Bool, data: Data)?
    var historyCache: (tick: Double, seconds: Double, maxPoints: Int, data: Data)?
    /// Set when the config on disk could not be used and the defaults were loaded instead.
    var configNotice: String?
    /// Set when the last change to pins or manual modifiers could not be saved.
    var manualSaveError: String?
    private var blindLogged = false
    /// Fan speeds read once per tick (history, summary).
    var tickRPM: [Double] = []
    private var lastProfileID: String?
    /// Extra status text for the engage delay / release grace.
    var transitionNote: String?
    var detailCache: (time: Double, snapshot: SensorSnapshot)?
    var sensorHold = SensorHold()

    /// Curve used for fans in "system" mode when modifiers or a mixed state require control.
    private let fallback: Curve = {
        guard case .curve(let c) = BuiltIn.balanced.mode(forFan: 0) else { fatalError("balanced must be a curve") }
        return c
    }()

    init() throws {
        driver = try FanDriver()
        sensors = try SensorReader()
        (config, configNotice) = ConfigStore.load()
        controllers = Array(repeating: FanControlState(), count: driver.count)
        fallbackControllers = controllers
        pipeline = CommandPipeline(fanCount: driver.count)
        controlPlan = sensors.plan(for: config.sensorNeed)
        Log.info("sensors: \(sensors.keys.count) SMC temperature keys; control reads \(controlPlan.smcKeyCount)\(controlPlan.readsHID ? " + HID" : "")")
        Log.info("fans: \(driver.count) — " + driver.limits.enumerated().map { "fan \($0.offset) \(Int($0.element.min))–\(Int($0.element.max)) RPM" }.joined(separator: ", "))
    }

    // MARK: Lifecycle

    /// Durations from clients: finite, positive, at most a day.
    static func checkDuration(_ seconds: Double?) throws {
        guard let s = seconds else { return }
        guard s.isFinite, s > 0, s <= 86_400 else { throw DaemonError("duration must be between 1 s and 24 h") }
    }

    private func saveManualState() {
        guard !restoringManualState else { return }
        do {
            try ManualState(bootTime: ManualState.currentBootTime(), overrides: overrides, modifiers: manualModifiers).save()
            manualSaveError = nil
        } catch {
            Log.error("manual state: saving failed: \(error)")
            manualSaveError = "\(error.localizedDescription)"
        }
    }

    func start() {
        if let data = try? Data(contentsOf: Self.historyURL),
           let h = try? ThermalJSON.decoder().decode(HistoryStore.self, from: data) {
            history = h
            Log.info("history: \(h.count) samples restored")
        }
        let crashLoop = CrashLoopGuard.recordStart()
        if crashLoop {
            Log.error("crashing repeatedly: not restoring pins and manual modifiers")
            try? FileManager.default.removeItem(at: ManualState.url)
        }
        selfTestReport = SelfTestStore.load()
        if selfTestReport?.os != SelfTestStore.currentOS {
            // New macOS (or first run): check that fan control still works, once things settle.
            scheduleAutomaticSelfTest(after: 120)
        }
        // Up for 5 minutes: the crash streak is over.
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { CrashLoopGuard.clear() }
        if !crashLoop, let saved = ManualState.load() {
            restoringManualState = true
            // Validated like a new pin: an invalid saved pin is dropped.
            overrides = saved.overrides.filter { $0.key >= 0 && $0.key < driver.count }
                .compactMapValues { try? $0.validated() }
            let now = MonotonicClock.now
            manualModifiers = saved.modifiers.filter { _, until in until.map { $0 > now } ?? true }
            restoringManualState = false
            if !overrides.isEmpty || !manualModifiers.isEmpty {
                Log.info("manual state restored: \(overrides.count) fan pin(s), modifiers \(manualModifiers.keys.sorted())")
            }
        }
        // Power source, Low Power Mode and thermal pressure changes re-evaluate rules at once.
        system.onChange = { [weak self] in self?.tick() }
        // Clean slate: a previous instance may have crashed while holding the fans.
        driver.releaseAll(reason: "startup")
        // A control loop that stops ticking (hung IOKit call, request backlog) hands the fans
        // back to macOS and restarts the daemon. Ticks come at most every 3 s.
        Watchdog.start(timeout: 20)
        Log.rotateIfLarge()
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
        CrashLoopGuard.clear()
        saveHistory()
    }

    func willSleep() {
        abortSelfTest("the Mac went to sleep")
        suspended = true
        Watchdog.pause(true)
        driver.releaseAll(reason: "system sleep")
        saveHistory()
        for i in controllers.indices { controllers[i].reset(); fallbackControllers[i].reset() }
        pipeline.reset() // no hour-old timers or commands after the wake
    }

    func didWake() {
        Log.info("system woke; resuming control")
        suspended = false
        Watchdog.pause(false)
        tick()
    }

    /// Leeway of 10 % lets macOS coalesce our wakeups with other timers.
    func reschedule(_ seconds: Double, immediately: Bool = false) {
        interval = seconds
        timer?.schedule(deadline: .now() + (immediately ? 0 : seconds), repeating: seconds,
                        leeway: .milliseconds(Int(seconds * 100)))
    }

    // MARK: Control loop

    func tick() {
        guard !suspended else { return }
        Watchdog.beat()
        let now = MonotonicClock.now
        let snapshot = sensors.read(controlPlan)
        let temperature: (SensorSource) -> Double? = { snapshot.value($0) }

        // Expire timed manual modifiers, then update the stack (including cooldowns).
        let unexpired = manualModifiers.filter { _, until in until.map { $0 > now } ?? true }
        if unexpired.count != manualModifiers.count { manualModifiers = unexpired } // didSet saves state
        if now - lastScan >= Daemon.idleInterval - 0.2 { scanWorkloads(now: now) }
        let rules = evaluateRules(now: now)
        let detected = detector.activeModifiers.union(rules.modifiers).filter { config.modifier($0) != nil }
        let entries = tracker.update(triggered: Set(manualModifiers.keys).union(detected), modifiers: config.modifiers,
                                     temperature: temperature, now: now)
        let hotspot = snapshot.value(config.safety.source)
        // Caps (e.g. quiet during calls) give way as the temperature nears the emergency.
        let effect = ModifierEffect.combine(entries).liftingCap(at: hotspot, safety: config.safety)

        let inEmergency = emergency.update(temperature: hotspot, safety: config.safety)
        let profile = rules.profile.flatMap { config.profile($0) } ?? config.profile(config.activeProfile) ?? BuiltIn.balanced
        if profile.id != lastProfileID {
            if lastProfileID != nil { for i in controllers.indices { controllers[i].reset() } }
            lastProfileID = profile.id
        }
        let curve = curveCommands(profile: profile, effect: effect, temperature: temperature, now: now)
        logEmergency(inEmergency, was: last?.emergency ?? false, hotspot: hotspot)
        var input = CommandPipeline.Input(
            curve: curve, safetyMissing: hotspot == nil, emergency: inEmergency, urgent: !overrides.isEmpty || !entries.isEmpty,
            controlling: !driver.held.isEmpty || driver.isUnlocking, timing: config.effectiveTiming, now: now,
            fallback: { self.fallbackCommands(effect: effect, temperature: temperature, now: now) }) // run within this tick
        input.selfTestRunning = selfTest != nil
        input.selfTestStep = { self.selfTestStep(now: now) }
        let out = pipeline.run(input)
        if let why = out.abortSelfTest { abortSelfTest(why) }
        if out.blind, !blindLogged {
            Log.error("sensor data missing for \(Int(CommandPipeline.blindAfter)) s; fans back to macOS")
        }
        blindLogged = out.blind
        transitionNote = out.note
        let commands = out.commands

        if driver.apply(commands) { scheduleRetry() }
        tickRPM = (0..<driver.count).map { driver.actualRPM($0) }
        displayTemps.update(snapshot, now: now)
        let display = displayTemps.hottest.flatMap { v in displayTemps.hottestGroup.map { (celsius: v, group: $0) } }
        last = TickState(snapshot: snapshot, profile: profile, entries: entries, hotspot: hotspot, display: display,
                         trend: displayTemps.trend.trend, rate: displayTemps.trend.rate, emergency: inEmergency, now: now)
        recordHistory(profile: profile, entries: entries, emergency: inEmergency, now: now,
                      hottest: snapshot.value(.hotspot))
        checkConflicts(now: now)

        // Adaptive rate: slow down only when nothing is happening and nothing is close.
        let busy = commands.contains { $0 != .system } || inEmergency || !entries.isEmpty || pipeline.handover.wantSince != nil
            || selfTest != nil
            || pipeline.rampDown.isEasing
            || driver.isUnlocking
        let headroom = thresholdHeadroom(snapshot: snapshot, hotspot: hotspot, profile: profile, effect: effect)
        adaptInterval(busy: busy, headroom: headroom)

        publishSummary()
    }

    /// Workload detection, at most every `idleInterval`.
    private func scanWorkloads(now: Double) {
        lastScan = now
        let before = detector.activeModifiers
        let rules = config.effectiveWorkloads
        // Gate: one cheap system call. Scan only when machine-wide CPU is clearly above its
        // learned background level, or a rule is being tracked (a scan as root costs
        // several ms; scanning every 2 s measured 0.38–0.47 % CPU).
        let open = scanGate.shouldScan(machineCPU: processes.systemCPUPercent(),
                                       lowestThreshold: WorkloadDetector.lowestThreshold(rules),
                                       tracking: detector.isTracking, now: now)
        if open {
            if !scanning { detector.resetBaseline(); scanning = true }
            detector.update(processes.sample(), rules: rules, now: now)
        } else if scanning {
            scanning = false
            detector.update([], rules: rules, now: now) // lets any pending release finish
        }
        let after = detector.activeModifiers
        guard after != before else { return }
        for id in after.subtracting(before) {
            let why = detector.matches.values.filter { $0.active && $0.modifier == id }.map(\.summary)
            Log.info("workload → \(id) on (\(why.joined(separator: "; ")))")
        }
        for id in before.subtracting(after) { Log.info("workload → \(id) off, cooldown starts") }
    }

    private func evaluateRules(now: Double) -> RuleEngine.Result {
        let rules = ruleEngine.evaluate(config.effectiveRules, context: system.update(now: now), now: Date(timeIntervalSinceReferenceDate: now))
        if rules.matching != ruleResult?.matching {
            Log.info("rules matching: \(rules.matching.isEmpty ? "none" : rules.matching.joined(separator: ", "))"
                + (rules.profile.map { " → profile \($0)" } ?? ""))
        }
        ruleResult = rules
        return rules
    }

    /// Missing safety data: a short gap holds the last commands; after 5 s the fans go back
    /// to macOS at once (no grace, no easing), because neither curves nor the emergency
    /// guard can work without readings and macOS has its own thermal management.
    /// (Only the safety source counts: a curve's own source may legitimately vanish, e.g. a
    /// GPU-only curve while the GPU is powered down; that fan then goes to macOS by itself.)
    /// What the curves, overrides and modifiers ask for.
    private func curveCommands(profile: Profile, effect: ModifierEffect, temperature: (SensorSource) -> Double?,
                               now: Double) -> [FanCommand] {
        var commands = (0..<driver.count).map { i in
            controllers[i].step(mode: overrides[i] ?? profile.mode(forFan: i), effect: effect,
                                fallback: fallback, temperature: temperature, now: now)
        }
        // Mixed state: once any fan is manual, Ftst is set and macOS no longer manages the
        // others reliably, so fans meant for "system" follow the fallback curve instead.
        if commands.contains(where: { $0 != .system }) {
            for i in commands.indices where commands[i] == .system {
                commands[i] = fallbackControllers[i].step(mode: .curve(mixedFallback), effect: effect,
                                                          fallback: fallback, temperature: temperature, now: now)
            }
        }
        // (Fans all on "system": the fallback controllers are stepped by `fallbackCommands`
        // while handing back, and reset otherwise.)
        else if driver.held.isEmpty && !driver.isUnlocking {
            for i in fallbackControllers.indices { fallbackControllers[i].reset() }
        }
        return commands
    }

    /// Fallback curve for "system" fans, never below minimum (macOS can't have them while
    /// any fan is manual).
    private var mixedFallback: Curve {
        var c = Curve(points: fallback.points, below: .minimum)
        c.source = fallback.source
        return c
    }

    /// What the fallback curve asks for every fan; used while handing the fans back.
    private func fallbackCommands(effect: ModifierEffect, temperature: (SensorSource) -> Double?, now: Double) -> [FanCommand] {
        (0..<driver.count).map { i in
            fallbackControllers[i].step(mode: .curve(mixedFallback), effect: effect, fallback: fallback,
                                        temperature: temperature, now: now)
        }
    }

    private func logEmergency(_ now: Bool, was: Bool, hotspot: Double?) {
        if now && !was {
            Log.notice("EMERGENCY: hotspot \(hotspot.map { String(format: "%.1f", $0) } ?? "?") °C ≥ \(config.safety.triggerCelsius) °C; all fans to max")
        } else if was && !now {
            Log.notice("emergency over")
        }
    }

    /// Other fan tools: a process check every 5 min (also when the log is checked for size).
    private func checkConflicts(now: Double) {
        guard now - conflictCheckedAt >= 300 else { return }
        conflictCheckedAt = now
        Log.rotateIfLarge()
        let found = FanToolConflicts.find(in: processes.sample().map(\.name))
        if found != conflictTools {
            if !found.isEmpty { Log.notice("other fan tools running: \(found.joined(separator: ", "))") }
            conflictTools = found
        }
    }

    private func adaptInterval(busy: Bool, headroom: Double?) {
        let next = busy || (headroom.map { $0 <= 8 } ?? false) ? Daemon.activeInterval
            : (!scanning && (headroom.map { $0 >= 15 } ?? false)) ? Daemon.quietInterval : Daemon.idleInterval
        if next != interval { reschedule(next) }
    }

    /// True within 8 °C of the lowest curve start in use, or 15 °C of the safety trigger.
    /// Degrees until the nearest threshold: each curve's start against its *own* sensor (plus
    /// the modifiers' curve offset), and the safety trigger − 15 against the hotspot. ≤ 8 ticks
    /// fast, ≥ 15 may tick slowly. Nil without a hotspot reading. Curves whose sensor reads
    /// nothing are skipped (that fan is with macOS anyway).
    private func thresholdHeadroom(snapshot: SensorSnapshot, hotspot: Double?, profile: Profile,
                                   effect: ModifierEffect) -> Double? {
        guard let t = hotspot else { return nil }
        var headroom = config.safety.triggerCelsius - 15 - t
        for i in 0..<driver.count {
            guard case .curve(let c) = overrides[i] ?? profile.mode(forFan: i),
                  let v = snapshot.value(c.source) else { continue }
            headroom = min(headroom, c.startCelsius - (v + effect.curveOffset))
        }
        return headroom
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

}

struct DaemonError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
