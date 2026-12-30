// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SMCKit
import ThermalCore

struct FanLimits {
    let min: Double
    let max: Double
}

/// Owns the fans at the SMC level: unlocking (Ftst), holding manual mode, writing
/// targets, and handing fans back to macOS. Not thread-safe: use from the main queue only.
///
/// Verified sequence on M4 Pro (docs/DESIGN.md §2):
/// - take: `Md=1` is rejected (0x82) while macOS owns the fan, so write `Ftst=1` and retry
///   `Md=1` every 100 ms; it is accepted ~8 s later.
/// - give back: `Md=0`, `Tg=0`, then `Ftst=0` once no fan is held; macOS reclaims (mode 3).
///   Clearing Ftst recovers fans even when their own writes are rejected.
///
/// Hazards found by `fanctl diag handoff`:
/// - Never write a target below `F{n}Mn` while a fan is manual. `Tg=0` stops the fan
///   *and locks it*: further Md/Tg writes return 0x82 until Ftst is cleared.
/// - While Ftst=1, macOS manages no fan at all: fans not in manual mode drop to mode 0
///   at ~min RPM. So the daemon holds every fan while any fan needs control.
final class FanDriver {
    private let smc: any FanSMC
    /// Monotonic seconds; tests pass their own.
    private let clock: () -> Double
    private var date: Date { Date(timeIntervalSinceReferenceDate: clock()) }
    let count: Int
    let limits: [FanLimits]
    private let modeKeys: [String]
    let hasFtst: Bool

    /// Fans currently in manual mode under our control.
    private(set) var held: Set<Int> = []
    /// When we wrote Ftst=1 for the current unlock attempt.
    private(set) var unlockStartedAt: Date?
    private var lastWritten: [Int: Double] = [:]
    /// Our own earlier targets per fan and when each was replaced. The SMC can still return one
    /// just after a write; that is not another program (see `isOwnStaleTarget`).
    private var replacedTargets: [Int: [(value: Double, at: Double)]] = [:]
    private var lagLogged = false
    /// Whether we may have left Ftst set. Tracked in memory so the idle path costs no SMC reads;
    /// `releaseAll` (run at startup) establishes the real state.
    private var ftstMaybeSet = true
    private var unlockFailures = 0
    /// After a timed-out attempt Ftst stays cleared this long, so the reset registers.
    private var unlockRetryAt: Date?
    private var unlockBlockedUntil: Date?
    /// Back-off after failed unlocks: 3 min, doubling up to 30 min; reset once a fan is held.
    private var unlockBackoff: TimeInterval = 180
    /// Consecutive failed target writes per fan.
    private var writeFailures: [Int: Int] = [:]
    /// True while manual mode is being left alone after repeated unlock failures.
    var unlockBlocked: Bool { unlockBlockedUntil.map { date < $0 } ?? false }

    convenience init() throws {
        try self.init(smc: SMC())
    }

    init(smc: any FanSMC, clock: @escaping () -> Double = { MonotonicClock.now }) throws {
        self.clock = clock
        // An unreadable FNum is an SMC problem (fail, launchd retries); 0 is a Mac without fans
        // (MacBook Air): the daemon then only monitors.
        let count: Int
        if !smc.exists("FNum") {
            count = 0
        } else {
            do { count = Int(try smc.readDouble("FNum")) } catch { throw DriverError("fan count (FNum) unreadable: \(error)") }
        }
        self.smc = smc
        self.count = count
        modeKeys = (0..<count).map { smc.exists("F\($0)md") ? "F\($0)md" : "F\($0)Md" }
        hasFtst = smc.exists("Ftst")
        // First thing, before anything can fail: hand the fans back to macOS. A previous run
        // may have been killed while holding them, and if this start fails below, launchd
        // retries while the fans would otherwise stay on that run's last target.
        for key in modeKeys { smc.zero(key) }
        if hasFtst { smc.zero("Ftst") }
        // A crash (Swift trap, segfault) or a hang must not leave the fans on our last target
        // either: the signal handler and the watchdog zero these keys.
        smc.installCrashGuard(zeroing: modeKeys + (hasFtst ? ["Ftst"] : []))

        limits = (0..<count).map { i in
            FanLimits(min: (try? smc.readDouble("F\(i)Mn")) ?? 0, max: (try? smc.readDouble("F\(i)Mx")) ?? 0)
        }
        // Without sane limits every target would be wrong (a 0 minimum gives 1 rpm targets, which
        // stop and lock a manual fan). Fail so launchd retries rather than run blind.
        for (i, l) in limits.enumerated() where !(l.min >= 300 && l.max > l.min + 500) {
            throw DriverError("fan \(i) limits unreadable or implausible (min \(l.min), max \(l.max))")
        }
    }

    struct Reading {
        let actual: Double
        let target: Double?
        let mode: Int?
    }

    func read(_ i: Int) -> Reading {
        Reading(
            actual: (try? smc.readDouble("F\(i)Ac")) ?? 0,
            target: try? smc.readDouble("F\(i)Tg"),
            mode: (try? smc.readDouble(modeKeys[i])).map { Int($0) }
        )
    }

    func actualRPM(_ i: Int) -> Double { (try? smc.readDouble("F\(i)Ac")) ?? 0 }

    var ftstSet: Bool { hasFtst && (try? smc.readDouble("Ftst")) == 1 }

    var isUnlocking: Bool { unlockStartedAt != nil }

    /// Times another writer changed a target we had set (see `apply`).
    private var overwrites: [Double] = []

    /// True when our fan targets were overwritten 3+ times in the last 2 minutes: another fan
    /// tool is writing to the SMC at the same time.
    var overwrittenRecently: Bool {
        let now = clock()
        return overwrites.filter { now - $0 < 120 }.count >= 3
    }

    /// Applies one command per fan.
    /// - Returns: true while some fan is still waiting to enter manual mode; the caller
    ///   should call again ~100 ms later.
    @discardableResult
    func apply(_ commands: [FanCommand]) -> Bool {
        precondition(commands.count == count)
        let wanted = Set(commands.indices.filter { commands[$0] != .system })

        guard !wanted.isEmpty else {
            if !held.isEmpty || ftstMaybeSet || unlockStartedAt != nil {
                releaseAll(reason: "all fans back to macOS")
            }
            return false
        }

        // Backing off after repeated unlock failures: macOS keeps the fans, no retries.
        if unlockBlocked { return false }

        // Fans that should go back to macOS while others stay manual.
        for i in held.subtracting(wanted) { releaseFan(i) }

        // Fans we believe we hold can be taken back (sleep, thermalmonitord): re-acquire.
        for i in held where (try? smc.readDouble(modeKeys[i])) != 1 {
            Log.notice("fan \(i) left manual mode (mode \(read(i).mode.map(String.init) ?? "?")); re-acquiring")
            held.remove(i)
            forgetTargets(i)
        }

        var pending = false
        for i in wanted.sorted() where !held.contains(i) {
            if !acquire(i) { pending = true }
        }
        if !pending { unlockStartedAt = nil }

        for i in wanted where held.contains(i) {
            guard case .percent(let p) = commands[i] else { continue }
            // rpm(forPercent:) never goes below Mn; the extra clamp guards against bad limits.
            let target = max(rpm(forPercent: p, min: limits[i].min, max: limits[i].max), limits[i].min, 1)
            let current = try? smc.readDouble("F\(i)Tg")
            if let last = lastWritten[i], abs(last - target) < 20, let current, abs(current - last) < 1 {
                continue // unchanged, and nobody overwrote it
            }
            if let last = lastWritten[i], let current, abs(current - last) >= 1 {
                noteMismatch(fan: i, current: current, last: last)
            }
            do {
                try smc.write("F\(i)Tg", value: target)
                recordTarget(target, fan: i)
                writeFailures[i] = nil
            } catch {
                Log.error("fan \(i): writing target \(Int(target)) failed: \(error)")
                writeFailures[i, default: 0] += 1
                if writeFailures[i, default: 0] >= Self.maxWriteFailures {
                    // The fan may be stuck on a low target (a locked fan rejects writes): give
                    // every fan back to macOS and leave them there for a while.
                    writeFailures = [:]
                    blockManualMode("fan \(i) rejected \(Self.maxWriteFailures) target writes in a row")
                    return false
                }
            }
        }
        return pending
    }

    /// How long after being replaced one of our targets may still be read back.
    static let readBackLag: Double = 3

    private func recordTarget(_ target: Double, fan i: Int) {
        let now = clock()
        if let last = lastWritten[i], last != target {
            replacedTargets[i] = replacedTargets[i, default: []].filter { now - $0.at < Self.readBackLag } + [(last, now)]
        }
        lastWritten[i] = target
    }

    private func forgetTargets(_ i: Int) {
        lastWritten[i] = nil
        replacedTargets[i] = nil
    }

    private func isOwnStaleTarget(_ value: Double, fan i: Int, now: Double) -> Bool {
        replacedTargets[i, default: []].contains { now - $0.at < Self.readBackLag && abs($0.value - value) < 1 }
    }

    /// The target read back is not the one we wrote last: our own previous one, or another writer.
    private func noteMismatch(fan i: Int, current: Double, last: Double) {
        let now = clock()
        if isOwnStaleTarget(current, fan: i, now: now) {
            if !lagLogged {
                lagLogged = true
                Log.info("fan \(i): target read-back lags (\(Int(current)), our previous target, instead of \(Int(last))); ignored")
            }
            return
        }
        overwrites = overwrites.filter { now - $0 < 120 } + [now]
        if overwrites.count == 3 {
            let previous = replacedTargets[i]?.last.map { "\(Int($0.value))" } ?? "none"
            Log.notice("fan \(i): target overwritten by another program (\(Int(current)) instead of \(Int(last)); our previous target: \(previous))")
        }
    }

    /// Tries to put fan `i` into manual mode. Returns true once it is held.
    private func acquire(_ i: Int) -> Bool {
        let key = modeKeys[i]
        if let until = unlockBlockedUntil, date < until { return false }
        if (try? smc.write(key, value: 1)) != nil, (try? smc.readDouble(key)) == 1 {
            // Never leave a manual fan on a stale target (a Tg of 0 from the last release locks it).
            forgetTargets(i)
            if (try? smc.write("F\(i)Tg", value: limits[i].min)) != nil {
                replacedTargets[i] = [(limits[i].min, clock())] // the real target follows right away
            }
            unlockFailures = 0
            unlockBackoff = 180
            let waited = unlockStartedAt.map { String(format: " (%.1f s after unlock)", date.timeIntervalSince($0)) } ?? ""
            Log.info("fan \(i) under manual control\(waited)")
            held.insert(i)
            return true
        }
        guard hasFtst else { return false }

        // Write Ftst once per unlock attempt. Its read-back lags the write, so re-checking
        // it would rewrite Ftst for every fan and retry, restarting thermalmonitord's handover.
        if unlockStartedAt == nil {
            if let retry = unlockRetryAt, date < retry { return false }
            unlockRetryAt = nil
            unlockStartedAt = date
            if !ftstSet {
                do {
                    ftstMaybeSet = true
                    try smc.write("Ftst", value: 1)
                    Log.info("unlock: Ftst=1, waiting for thermalmonitord to yield")
                } catch {
                    Log.error("unlock: writing Ftst failed: \(error)")
                    unlockStartedAt = nil
                }
            }
        }
        if let started = unlockStartedAt, date.timeIntervalSince(started) > 30 {
            unlockFailures += 1
            unlockStartedAt = nil
            if unlockFailures >= 2 {
                // Something keeps refusing manual mode (macOS change, another tool): give the
                // fans back to macOS and stop toggling Ftst (which leaves every fan near minimum
                // while it waits) for a while, longer each time.
                unlockFailures = 0
                blockManualMode("fan \(i) refused manual mode twice")
            } else {
                Log.error("unlock: fan \(i) still refused manual mode after 30 s; resetting Ftst and retrying")
                try? smc.write("Ftst", value: 0)
                unlockRetryAt = date.addingTimeInterval(1)
            }
        }
        return false
    }

    /// - Parameter final: true when Ftst is cleared right after (full release). Only then is
    ///   `Tg=0` written; while other fans stay held, a zero target could lock the fan.
    private func releaseFan(_ i: Int, final: Bool = false) {
        var modeReleased = true
        do { try smc.write(modeKeys[i], value: 0) } catch {
            modeReleased = false
            Log.error("fan \(i): release mode failed: \(error)")
        }
        // Tg=0 on a fan still in manual mode stops and locks it: only after Md=0 succeeded.
        if final && modeReleased {
            do { try smc.write("F\(i)Tg", value: 0) } catch { Log.error("fan \(i): reset target failed: \(error)") }
        }
        held.remove(i)
        forgetTargets(i)
        Log.info("fan \(i) returned to macOS")
    }

    static let maxWriteFailures = 5

    /// Gives the fans to macOS and stops taking them for the current back-off, then doubles it.
    private func blockManualMode(_ why: String) {
        Log.error("\(why); leaving fans to macOS for \(Int(unlockBackoff / 60)) min")
        unlockBlockedUntil = date.addingTimeInterval(unlockBackoff)
        unlockBackoff = min(unlockBackoff * 2, 1800)
        releaseAll(reason: why)
    }

    /// Hands every fan back to macOS and clears the unlock. Safe to call at any time.
    func releaseAll(reason: String) {
        Log.info("releasing all fans: \(reason)")
        for i in 0..<count where held.contains(i) || read(i).mode == 1 {
            releaseFan(i, final: true)
        }
        // Always clear Ftst (its read-back lags and can fail); retry on later ticks until it sticks.
        var cleared = true
        if hasFtst {
            do { try smc.write("Ftst", value: 0) } catch {
                cleared = false
                Log.error("clearing Ftst failed: \(error)")
            }
        }
        held.removeAll()
        unlockStartedAt = nil
        ftstMaybeSet = !cleared
    }
}

struct DriverError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
