// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SMCKit
import ThermalCore

// MARK: - Self-check

extension Daemon {
    func startSelfTest(automatic: Bool) throws {
        if driver.limits.isEmpty { throw DaemonError("this Mac has no fans") }
        if selfTest != nil { throw DaemonError("a self-check is already running") }
        if suspended { throw DaemonError("the Mac is going to sleep") }
        if last?.emergency == true { throw DaemonError("emergency cooling is active; try again when it has cooled down") }
        if let t = last?.hotspot, t >= config.safety.triggerCelsius - 15 {
            throw DaemonError(String(format: "too hot right now (%.0f °C); try again when it has cooled down", t))
        }
        // The check drives the fans at its own speed: not while they need more than that.
        if lastCommands.contains(where: { $0.percentValue > SelfTestRun.spinPercent }) {
            throw DaemonError("the fans are busy cooling; try again when the Mac is idle")
        }
        var report = SelfTestReport(started: Date(), os: SelfTestStore.currentOS, automatic: automatic)
        // Static checks.
        let limits = driver.limits.enumerated().map { "fan \($0.offset): \(Int($0.element.min))–\(Int($0.element.max)) rpm" }
        report.steps.append(.init("Fans", ok: driver.count >= 1, "\(driver.count) fan(s); " + limits.joined(separator: ", ")))
        report.steps.append(.init("Unlock key (Ftst)", ok: driver.hasFtst,
                                  driver.hasFtst ? "present" : "missing: this macOS may hand fans over differently"))
        let cpu = last?.snapshot.value(SensorSource(["group:cpu"]))
        let gpu = last?.snapshot.value(SensorSource(["group:gpu"]))
        report.steps.append(.init("Temperature sensors", ok: cpu != nil,
                                  "CPU " + (cpu.map { String(format: "%.0f °C", $0) } ?? "unreadable")
                                      + ", GPU " + (gpu.map { String(format: "%.0f °C", $0) } ?? "unreadable (may be powered down)")))
        selfTestReport = report
        selfTest = SelfTestRun()
        Log.notice("self-check started (\(automatic ? "automatic, new macOS" : "requested"))")
        reschedule(Daemon.activeInterval, immediately: true)
    }

    /// Commands for this tick, or nil when the run has just finished.
    func selfTestStep(now: Double) -> [FanCommand]? {
        guard var run = selfTest else { return nil }
        let readings = (0..<driver.count).map { driver.read($0) }
        let o = SelfTestRun.Observation(
            now: now, rpm: readings.map(\.actual),
            minRPM: driver.limits.map(\.min), maxRPM: driver.limits.map(\.max),
            manual: readings.map { $0.mode == 1 }, ftstSet: driver.ftstSet, unlockBlocked: driver.unlockBlocked)
        let commands = run.step(o)
        selfTest = run
        if commands == nil { finishSelfTest() }
        return commands
    }

    func abortSelfTest(_ why: String) {
        guard var run = selfTest else { return }
        run.abort(why)
        selfTest = run
        finishSelfTest()
    }

    private func finishSelfTest() {
        guard let run = selfTest, var report = selfTestReport else { selfTest = nil; return }
        selfTest = nil
        report.steps += run.steps
        report.finished = Date()
        selfTestReport = report
        SelfTestStore.save(report)
        if report.passed == true {
            Log.notice("self-check passed")
        } else {
            Log.error("self-check FAILED: " + (report.firstFailure.map { "\($0.name): \($0.detail)" } ?? "?"))
        }
        // Normal control resumes from a clean state.
        for i in controllers.indices { controllers[i].reset(); fallbackControllers[i].reset() }
        lastPushed = nil
    }

    func scheduleAutomaticSelfTest(after seconds: Double) {
        guard !driver.limits.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            do {
                try self.startSelfTest(automatic: true)
            } catch {
                Log.info("automatic self-check postponed: \(error)")
                self.scheduleAutomaticSelfTest(after: 600)
            }
        }
    }
}
