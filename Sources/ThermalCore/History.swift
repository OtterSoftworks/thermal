// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// One history sample (5 s bucket, or a wider downsampled bucket in query results).
public struct HistorySample: Codable, Equatable, Sendable {
    /// Seconds since the reference date, start of the bucket.
    public var time: Double
    /// Smoothed CPU / GPU category averages (nil when unknown).
    public var cpu: Double?
    public var gpu: Double?
    /// Highest single reading in the bucket.
    public var hotspot: Double?
    /// Actual fan speeds.
    public var rpm: [Double]

    public init(time: Double, cpu: Double?, gpu: Double?, hotspot: Double?, rpm: [Double]) {
        self.time = time
        self.cpu = cpu
        self.gpu = gpu
        self.hotspot = hotspot
        self.rpm = rpm
    }
}

/// Something worth marking on the timeline: profile change, modifier on/off, emergency…
public struct HistoryEvent: Codable, Equatable, Sendable {
    public var time: Double
    public var kind: String // "profile", "modifier", "emergency", "rule"
    public var text: String

    public init(time: Double, kind: String, text: String) {
        self.time = time
        self.kind = kind
        self.text = text
    }
}

/// Fixed-interval history of the last `span` seconds, stored as Float32 columns (NaN = nil) so
/// 24 h at 5 s is ~17 k rows and ~0.4 MB in memory and on disk.
public struct HistoryStore: Codable, Sendable {
    public static let interval = 5.0
    public static let span = 24 * 3600.0
    public static let maxEvents = 1000
    static var capacity: Int { Int(span / interval) }

    public private(set) var times: [Double] = []
    private var cpu: [Float] = []
    private var gpu: [Float] = []
    private var hot: [Float] = []
    private var rpm: [[Float]] = [] // per fan
    public private(set) var events: [HistoryEvent] = []

    // Bucket being filled.
    private var bucketStart: Double?
    private var acc = Accumulator()

    private struct Accumulator: Codable, Sendable {
        var n = 0
        var cpuSum = 0.0, cpuN = 0
        var gpuSum = 0.0, gpuN = 0
        var hotMax: Double?
        var rpmSum: [Double] = []

        mutating func add(_ s: HistorySample) {
            n += 1
            if let c = s.cpu { cpuSum += c; cpuN += 1 }
            if let g = s.gpu { gpuSum += g; gpuN += 1 }
            if let h = s.hotspot { hotMax = max(hotMax ?? h, h) }
            if rpmSum.count < s.rpm.count { rpmSum += Array(repeating: 0, count: s.rpm.count - rpmSum.count) }
            for (i, r) in s.rpm.enumerated() { rpmSum[i] += r }
        }
    }

    public init() {}

    public var count: Int { times.count }

    /// Adds a reading (any rate); readings are averaged into 5 s buckets (hotspot: max).
    public mutating func record(_ s: HistorySample) {
        let start = (s.time / Self.interval).rounded(.down) * Self.interval
        if let b = bucketStart, b != start { flush() }
        if bucketStart == nil { bucketStart = start }
        acc.add(s)
    }

    public mutating func event(_ e: HistoryEvent) {
        events.append(e)
        if events.count > Self.maxEvents { events.removeFirst(events.count - Self.maxEvents) }
    }

    /// Closes the current bucket (also call before saving).
    public mutating func flush() {
        guard let b = bucketStart, acc.n > 0 else { bucketStart = nil; return }
        times.append(b)
        cpu.append(acc.cpuN > 0 ? Float(acc.cpuSum / Double(acc.cpuN)) : .nan)
        gpu.append(acc.gpuN > 0 ? Float(acc.gpuSum / Double(acc.gpuN)) : .nan)
        hot.append(acc.hotMax.map(Float.init) ?? .nan)
        let fans = max(rpm.count, acc.rpmSum.count)
        while rpm.count < fans { rpm.append(Array(repeating: .nan, count: times.count - 1)) }
        for i in 0..<fans {
            rpm[i].append(i < acc.rpmSum.count ? Float(acc.rpmSum[i] / Double(acc.n)) : .nan)
        }
        bucketStart = nil
        acc = Accumulator()
        trim()
    }

    private mutating func trim() {
        guard let last = times.last else { return }
        let cutoff = last - Self.span
        let drop = times.prefix { $0 < cutoff }.count + max(0, times.count - Self.capacity)
        guard drop > 0 else { return }
        let k = min(drop, times.count)
        times.removeFirst(k); cpu.removeFirst(k); gpu.removeFirst(k); hot.removeFirst(k)
        for i in rpm.indices { rpm[i].removeFirst(min(k, rpm[i].count)) }
        if let first = times.first { events.removeAll { $0.time < first - Self.interval } }
    }

    /// Samples from `since` on, downsampled to at most `maxPoints` buckets: temperatures and
    /// rpm averaged, hotspot as the bucket maximum (so short peaks stay visible).
    public func query(since: Double, maxPoints: Int) -> [HistorySample] {
        guard let first = times.firstIndex(where: { $0 >= since }) else { return [] }
        let n = times.count - first
        let per = max(1, Int((Double(n) / Double(max(1, maxPoints))).rounded(.up)))
        var out: [HistorySample] = []
        out.reserveCapacity(n / per + 1)
        var i = first
        while i < times.count {
            let end = min(times.count, i + per)
            func mean(_ col: [Float]) -> Double? {
                var sum = 0.0, c = 0
                for j in i..<end where j < col.count && !col[j].isNaN { sum += Double(col[j]); c += 1 }
                return c > 0 ? sum / Double(c) : nil
            }
            var hmax: Double?
            for j in i..<end where !hot[j].isNaN { hmax = max(hmax ?? Double(hot[j]), Double(hot[j])) }
            out.append(HistorySample(time: times[i], cpu: mean(cpu), gpu: mean(gpu), hotspot: hmax,
                                     rpm: rpm.map { mean($0) ?? 0 }))
            i = end
        }
        return out
    }

    public func events(since: Double) -> [HistoryEvent] { events.filter { $0.time >= since } }

    // MARK: Compact encoding (Float32 columns as base64)

    private enum CodingKeys: String, CodingKey { case times, cpu, gpu, hot, rpm, events }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        times = try c.decode([Double].self, forKey: .times)
        cpu = Self.floats(try c.decode(Data.self, forKey: .cpu))
        gpu = Self.floats(try c.decode(Data.self, forKey: .gpu))
        hot = Self.floats(try c.decode(Data.self, forKey: .hot))
        rpm = try c.decode([Data].self, forKey: .rpm).map(Self.floats)
        events = try c.decode([HistoryEvent].self, forKey: .events)
        let n = times.count
        guard cpu.count == n, gpu.count == n, hot.count == n, rpm.allSatisfy({ $0.count == n }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "column lengths differ"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(times, forKey: .times)
        try c.encode(Self.data(cpu), forKey: .cpu)
        try c.encode(Self.data(gpu), forKey: .gpu)
        try c.encode(Self.data(hot), forKey: .hot)
        try c.encode(rpm.map(Self.data), forKey: .rpm)
        try c.encode(events, forKey: .events)
    }

    private static func data(_ f: [Float]) -> Data { f.withUnsafeBufferPointer { Data(buffer: $0) } }
    private static func floats(_ d: Data) -> [Float] {
        d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

/// The daemon's answer to a history request.
public struct HistoryReply: Codable, Sendable {
    public var samples: [HistorySample]
    public var events: [HistoryEvent]
    public var summary: HistorySummary

    public init(samples: [HistorySample], events: [HistoryEvent], summary: HistorySummary) {
        self.samples = samples
        self.events = events
        self.summary = summary
    }
}

/// Summary of a stretch of history, for `fanctl history` and the app.
public struct HistorySummary: Codable, Equatable, Sendable {
    public var seconds: Double
    public var cpuMean: Double?
    public var cpuMax: Double?
    public var gpuMean: Double?
    public var hotspotMax: Double?
    /// Share of the time any fan spun (rpm > 0).
    public var fansOnShare: Double
    public var rpmMax: Double

    public init(_ samples: [HistorySample]) {
        func vals(_ k: (HistorySample) -> Double?) -> [Double] { samples.compactMap(k) }
        let cpu = vals(\.cpu), gpu = vals(\.gpu), hot = vals(\.hotspot)
        seconds = (samples.last?.time ?? 0) - (samples.first?.time ?? 0)
        cpuMean = cpu.isEmpty ? nil : cpu.reduce(0, +) / Double(cpu.count)
        cpuMax = cpu.max()
        gpuMean = gpu.isEmpty ? nil : gpu.reduce(0, +) / Double(gpu.count)
        hotspotMax = hot.max()
        let on = samples.filter { ($0.rpm.max() ?? 0) > 1 }.count
        fansOnShare = samples.isEmpty ? 0 : Double(on) / Double(samples.count)
        rpmMax = samples.compactMap { $0.rpm.max() }.max() ?? 0
    }
}
