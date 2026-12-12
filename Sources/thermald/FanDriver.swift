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
    private let smc: SMC
    let count: Int
    let limits: [FanLimits]
    private let modeKeys: [String]
    private let hasFtst: Bool

    /// Fans currently in manual mode under our control.
    private(set) var held: Set<Int> = []
    /// When we wrote Ftst=1 for the current unlock attempt.
    private(set) var unlockStartedAt: Date?
    private var lastWritten: [Int: Double] = [:]
    /// Whether we may have left Ftst set. Tracked in memory so the idle path costs no SMC reads;
    /// `releaseAll` (run at startup) establishes the real state.
    private var ftstMaybeSet = true

    init() throws {
        let smc = try SMC()
        let count = Int((try? smc.readDouble("FNum")) ?? 0)
        self.smc = smc
        self.count = count
        limits = (0..<count).map { i in
            FanLimits(min: (try? smc.readDouble("F\(i)Mn")) ?? 0, max: (try? smc.readDouble("F\(i)Mx")) ?? 0)
        }
        modeKeys = (0..<count).map { smc.exists("F\($0)md") ? "F\($0)md" : "F\($0)Md" }
        hasFtst = smc.exists("Ftst")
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
        let now = Date().timeIntervalSinceReferenceDate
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

        // Fans that should go back to macOS while others stay manual.
        for i in held.subtracting(wanted) { releaseFan(i) }

        // Fans we believe we hold can be taken back (sleep, thermalmonitord): re-acquire.
        for i in held where (try? smc.readDouble(modeKeys[i])) != 1 {
            Log.notice("fan \(i) left manual mode (mode \(read(i).mode.map(String.init) ?? "?")); re-acquiring")
            held.remove(i)
            lastWritten[i] = nil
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
                let now = Date().timeIntervalSinceReferenceDate
                overwrites = overwrites.filter { now - $0 < 120 } + [now]
                if overwrites.count == 3 { Log.notice("fan \(i): target overwritten by another program (\(Int(current)) instead of \(Int(last)))") }
            }
            do {
                try smc.write("F\(i)Tg", value: target)
                lastWritten[i] = target
            } catch {
                Log.error("fan \(i): writing target \(Int(target)) failed: \(error)")
            }
        }
        return pending
    }

    /// Tries to put fan `i` into manual mode. Returns true once it is held.
    private func acquire(_ i: Int) -> Bool {
        let key = modeKeys[i]
        if (try? smc.write(key, value: 1)) != nil, (try? smc.readDouble(key)) == 1 {
            let waited = unlockStartedAt.map { String(format: " (%.1f s after unlock)", Date().timeIntervalSince($0)) } ?? ""
            Log.info("fan \(i) under manual control\(waited)")
            held.insert(i)
            lastWritten[i] = nil
            return true
        }
        guard hasFtst else { return false }

        // Write Ftst once per unlock attempt. Its read-back lags the write, so re-checking
        // it would rewrite Ftst for every fan and retry, restarting thermalmonitord's handover.
        if unlockStartedAt == nil {
            unlockStartedAt = Date()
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
        if let started = unlockStartedAt, Date().timeIntervalSince(started) > 30 {
            Log.error("unlock: fan \(i) still refused manual mode after 30 s; resetting Ftst and retrying")
            try? smc.write("Ftst", value: 0)
            unlockStartedAt = nil
        }
        return false
    }

    /// - Parameter final: true when Ftst is cleared right after (full release). Only then is
    ///   `Tg=0` written; while other fans stay held, a zero target could lock the fan.
    private func releaseFan(_ i: Int, final: Bool = false) {
        do { try smc.write(modeKeys[i], value: 0) } catch { Log.error("fan \(i): release mode failed: \(error)") }
        if final {
            do { try smc.write("F\(i)Tg", value: 0) } catch { Log.error("fan \(i): reset target failed: \(error)") }
        }
        held.remove(i)
        lastWritten[i] = nil
        Log.info("fan \(i) returned to macOS")
    }

    /// Hands every fan back to macOS and clears the unlock. Safe to call at any time.
    func releaseAll(reason: String) {
        Log.info("releasing all fans: \(reason)")
        for i in 0..<count where held.contains(i) || read(i).mode == 1 {
            releaseFan(i, final: true)
        }
        if ftstSet {
            do { try smc.write("Ftst", value: 0) } catch { Log.error("clearing Ftst failed: \(error)") }
        }
        held.removeAll()
        unlockStartedAt = nil
        ftstMaybeSet = false
    }
}
