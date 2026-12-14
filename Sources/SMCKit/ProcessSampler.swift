// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import CSMC
import Foundation
import ThermalCore

/// Lists all processes with their CPU time (root sees everything). ~0.5 ms for ~500
/// processes; the buffer is allocated once.
public final class ProcessSampler {
    private var buffer = [CSMCProc](repeating: CSMCProc(), count: 4096)

    private var lastTicks: (busy: UInt64, total: UInt64)?
    private let cores = Double(ProcessInfo.processInfo.activeProcessorCount)

    public init() {}

    /// Whole-machine CPU since the previous call, in % of one core (one cheap system call).
    /// nil on the first call.
    public func systemCPUPercent() -> Double? {
        var busy: UInt64 = 0, total: UInt64 = 0
        csmc_cpu_ticks(&busy, &total)
        defer { lastTicks = (busy, total) }
        guard let last = lastTicks, total > last.total else { return nil }
        return Double(busy &- last.busy) / Double(total - last.total) * cores * 100
    }

    public func sample() -> [ProcessSample] {
        let n = buffer.withUnsafeMutableBufferPointer { csmc_processes($0.baseAddress, Int32($0.count)) }
        var out: [ProcessSample] = []
        out.reserveCapacity(Int(n))
        for i in 0..<Int(n) {
            let p = buffer[i]
            var raw = p.name
            let size = MemoryLayout.size(ofValue: raw)
            let name = withUnsafePointer(to: &raw) {
                $0.withMemoryRebound(to: CChar.self, capacity: size) { String(cString: $0) }
            }
            var rawArgs = p.args
            let argsSize = MemoryLayout.size(ofValue: rawArgs)
            let args = withUnsafePointer(to: &rawArgs) {
                $0.withMemoryRebound(to: CChar.self, capacity: argsSize) { String(cString: $0) }
            }
            out.append(ProcessSample(pid: p.pid, ppid: p.ppid, start: p.start_usec, cpuNanos: p.cpu_ns,
                                     childNanos: p.child_ns, name: name,
                                     args: args.isEmpty ? [] : args.lowercased().split(separator: " ").map(String.init)))
        }
        return out
    }
}
