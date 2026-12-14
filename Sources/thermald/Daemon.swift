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
    private(set) var config: ThermalConfig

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

    var lastCommands: [FanCommand]
    private var retrying = false
    var suspended = false
    /// Running self-check, and the last report (also while running).
    var selfTest: SelfTestRun?
    var selfTestReport: SelfTestReport?
    private var timer: DispatchSourceTimer?
    private var interval = Daemon.activeInterval
    private var controlPlan: SensorReader.Plan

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
    private var rampDown = RampDownLimiter()
    private let processes = ProcessSampler()
    var detector = WorkloadDetector()
    private var lastScan = -Double.infinity
    private var scanning = false
    private var scanGate = ScanGate()
    let system = SystemContext()
    private var ruleEngine = RuleEngine()
    var ruleResult: RuleEngine.Result?
    var last: TickState?

    /// Subscribed clients (menu bar apps) and the summary they were last sent.
    var subscribers: [ObjectIdentifier: NSXPCConnection] = [:]
    /// Subscription order, oldest first (for evicting a user's oldest subscription).
    var subscriberOrder: [ObjectIdentifier] = []
    var lastPushed: ThermalSummary?
    private var wantSince: Double?
    private var idleSince: Double?
    /// When control data (safety source or a curve's source) went missing.
    private var noDataSince: Double?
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
        config = ConfigStore.load()
        controllers = Array(repeating: FanControlState(), count: driver.count)
        fallbackControllers = controllers
        lastCommands = Array(repeating: .system, count: driver.count)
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
        ManualState(bootTime: ManualState.currentBootTime(), overrides: overrides, modifiers: manualModifiers).save()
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
            overrides = saved.overrides.filter { $0.key >= 0 && $0.key < driver.count }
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
        driver.releaseAll(reason: "system sleep")
        saveHistory()
        for i in controllers.indices { controllers[i].reset(); fallbackControllers[i].reset() }
    }

    func didWake() {
        Log.info("system woke; resuming control")
        suspended = false
        tick()
    }

    /// Leeway of 10 % lets macOS coalesce our wakeups with other timers.
    func reschedule(_ seconds: Double, immediately: Bool = false) {
        interval = seconds
        timer?.schedule(deadline: .now() + (immediately ? 0 : seconds), repeating: seconds,
                        leeway: .milliseconds(Int(seconds * 100)))
    }

    // MARK: Control loop

    private func tick() {
        guard !suspended else { return }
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
        let effect = ModifierEffect.combine(entries)

        let hotspot = snapshot.value(config.safety.source)
        let inEmergency = emergency.update(temperature: hotspot, safety: config.safety)
        let profile = rules.profile.flatMap { config.profile($0) } ?? config.profile(config.activeProfile) ?? BuiltIn.balanced
        if profile.id != lastProfileID {
            if lastProfileID != nil { for i in controllers.indices { controllers[i].reset() } }
            lastProfileID = profile.id
        }
        let (missing, blind) = sensorGap(hotspot: hotspot, now: now)

        var commands = curveCommands(profile: profile, effect: effect, temperature: temperature, now: now)
        let wasEmergency = last?.emergency ?? false
        if missing && !blind {
            commands = lastCommands // brief gap: keep doing what we did
        }
        applyHandoverDelays(&commands, urgent: inEmergency || !overrides.isEmpty || !entries.isEmpty,
                            emergency: inEmergency, now: now)
        if missing && !blind { transitionNote = "sensor data missing, holding" }
        applyEmergency(&commands, inEmergency: inEmergency, wasEmergency: wasEmergency, hotspot: hotspot)
        applyFinalStage(&commands, inEmergency: inEmergency, blind: blind, hotspot: hotspot, now: now)

        lastCommands = commands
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
        let busy = commands.contains { $0 != .system } || inEmergency || !entries.isEmpty || wantSince != nil
            || selfTest != nil
            || rampDown.isEasing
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
    private func sensorGap(hotspot: Double?, now: Double) -> (missing: Bool, blind: Bool) {
        let missing = hotspot == nil
        if missing { noDataSince = noDataSince ?? now } else { noDataSince = nil; blindLogged = false }
        return (missing, noDataSince.map { now - $0 >= 5 } ?? false)
    }

    /// What the curves, overrides and modifiers ask for.
    private func curveCommands(profile: Profile, effect: ModifierEffect, temperature: (SensorSource) -> Double?,
                               now: Double) -> [FanCommand] {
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
        return commands
    }

    private func applyEmergency(_ commands: inout [FanCommand], inEmergency: Bool, wasEmergency: Bool, hotspot: Double?) {
        if inEmergency {
            if !wasEmergency {
                Log.notice("EMERGENCY: hotspot \(hotspot.map { String(format: "%.1f", $0) } ?? "?") °C ≥ \(config.safety.triggerCelsius) °C; all fans to max")
            }
            commands = Array(repeating: .percent(100), count: driver.count)
        } else if wasEmergency {
            Log.notice("emergency over")
        }
    }

    /// Self-check, missing sensors, or else the ramp-down easing.
    private func applyFinalStage(_ commands: inout [FanCommand], inEmergency: Bool, blind: Bool, hotspot: Double?, now: Double) {
        // Self-check (fanctl doctor / after a macOS update). Emergency and missing sensors win.
        if selfTest != nil {
            if inEmergency { abortSelfTest("emergency cooling started") }
            else if blind { abortSelfTest("sensor data went missing") }
            else if let cmds = selfTestStep(now: now) {
                // Exact commands: no easing, and a release must reach macOS at once.
                commands = cmds
                transitionNote = "self-check running"
                return
            }
        }
        if blind {
            if !blindLogged {
                Log.error("sensor data missing for 5 s (safety source \(hotspot == nil ? "unreadable" : "ok")); fans back to macOS")
                blindLogged = true
            }
            commands = Array(repeating: .system, count: driver.count)
            idleSince = nil
            transitionNote = "sensors unavailable, macOS controls the fans"
        } else {
            rampDown.apply(&commands, percentPerSecond: config.effectiveTiming.rampDownPercentPerSecond, now: now)
            if rampDown.isEasing, transitionNote == nil { transitionNote = "easing down" }
        }
    }

    /// Other fan tools: a process check every 5 min.
    private func checkConflicts(now: Double) {
        guard now - conflictCheckedAt >= 300 else { return }
        conflictCheckedAt = now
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

    /// Engage delay and release grace (see the constants). `urgent` skips the engage delay.
    private func applyHandoverDelays(_ commands: inout [FanCommand], urgent: Bool, emergency: Bool, now: Double) {
        let controlling = !driver.held.isEmpty || driver.isUnlocking
        transitionNote = nil
        // The emergency holds 100 % regardless; the release grace starts fresh once it ends.
        if emergency { idleSince = nil; wantSince = nil; return }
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

    // MARK: Requests

    func handle(_ request: ThermalRequest) throws -> Data? {
        let now = MonotonicClock.now
        switch request {
        case .setProfile(let id):
            guard config.profile(id) != nil else { throw DaemonError("unknown profile '\(id)'") }
            config.activeProfile = id
            ruleEngine.userPickedProfile()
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
            config = new
            controlPlan = sensors.plan(for: config.sensorNeed(overrides: Array(overrides.values)))
            ConfigStore.save(config)
            Log.info("config replaced (\(new.profiles.count) profiles, \(new.modifiers.count) modifiers)")
        }
        tick()
        return nil
    }

}

struct DaemonError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
