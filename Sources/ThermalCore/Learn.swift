// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// A busy process no workload rule knows, offered as a new workload ("learn mode").
public struct WorkloadSuggestion: Codable, Hashable, Sendable, Identifiable {
    /// Process name as rules match it (lowercased; for interpreters, the script or tool name).
    public var name: String
    /// Total time it ran at or above `WorkloadLearner.heavyCPU`.
    public var heavySeconds: Double
    public var peakCPU: Double
    /// Reference-date seconds.
    public var lastSeen: Double

    public var id: String { name }

    public init(name: String, heavySeconds: Double, peakCPU: Double, lastSeen: Double) {
        self.name = name
        self.heavySeconds = heavySeconds
        self.peakCPU = peakCPU
        self.lastSeen = lastSeen
    }
}

/// Notices processes that work hard but match no named workload rule, and suggests them once
/// they have been heavy for a while in total. In memory only; pure (time passed in).
public struct WorkloadLearner: Sendable {
    /// "Heavy": at least this much CPU (% of one core) summed over processes of that name.
    public static let heavyCPU = 150.0
    /// Suggested after this much heavy time in total.
    public static let suggestAfter = 60.0
    /// Forgotten after this long without being heavy.
    public static let forgetAfter = 24 * 3600.0
    static let maxTracked = 200

    /// System and desktop processes that are busy now and then but are not workloads.
    public static let neverSuggest: Set<String> = [
        "kernel_task", "windowserver", "launchd", "mds", "mds_stores", "mdworker", "mdworker_shared",
        "mediaanalysisd", "photoanalysisd", "backupd", "softwareupdated", "coreaudiod", "bird", "cloudd",
        "fseventsd", "corespotlightd", "suggestd", "xprotectservice", "syspolicyd", "trustd", "logd",
        "powerd", "spotlight", "thermal", "fanctl", "nl.ottersoftware.thermal.daemon", "thermald", "sysmond",
        "runningboardd", "opendirectoryd", "distnoted", "coreduetd", "symptomsd", "nsurlsessiond",
    ]

    private struct Track: Sendable { var heavy: Double; var peak: Double; var lastSeen: Double }
    private var tracks: [String: Track] = [:]
    private var lastTime: Double?

    public init() {}

    /// The name a rule would match: the process name, or for interpreters (node, java, python…)
    /// their first non-flag argument without a file extension ("tsc", "gradle-launcher-8.5").
    /// An argument is used only if it looks like a tool or script name (letters, digits, `._+-`,
    /// at most 64 characters): never a path, a value or anything that could carry a secret.
    public static func learnName(_ s: ProcessSample) -> String {
        if let first = s.args.first, looksLikeToolName(first) {
            var n = first
            for ext in [".js", ".mjs", ".cjs", ".py", ".jar", ".rb", ".pl", ".sh", ".ts"] where n.hasSuffix(ext) {
                n.removeLast(ext.count)
                break
            }
            if !n.isEmpty { return n }
        }
        return WorkloadDetector.key(s.name)
    }

    static func looksLikeToolName(_ s: String) -> Bool {
        guard (1...64).contains(s.count), let head = s.unicodeScalars.first,
              CharacterSet.lowercaseLetters.contains(head) || CharacterSet.decimalDigits.contains(head) else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._+-")
        return s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// One scan: CPU per unclaimed process. `known` holds every name any rule lists (enabled
    /// or not), lowercased.
    mutating func update(unclaimed: [(sample: ProcessSample, cpu: Double)], known: Set<String>, now: Double) {
        let dt = lastTime.map { min(max(now - $0, 0), 5) } ?? 0 // gaps between scans don't count
        lastTime = now
        var byName: [String: Double] = [:]
        for (s, cpu) in unclaimed {
            let name = Self.learnName(s)
            guard !Self.neverSuggest.contains(name), !name.hasPrefix("com.apple."), !known.contains(name) else { continue }
            byName[name, default: 0] += cpu
        }
        for (name, cpu) in byName where cpu >= Self.heavyCPU {
            var t = tracks[name] ?? Track(heavy: 0, peak: 0, lastSeen: now)
            t.heavy += dt
            t.peak = max(t.peak, cpu)
            t.lastSeen = now
            tracks[name] = t
        }
        tracks = tracks.filter { now - $0.value.lastSeen < Self.forgetAfter }
        if tracks.count > Self.maxTracked {
            let keep = tracks.sorted { $0.value.heavy > $1.value.heavy }.prefix(Self.maxTracked)
            tracks = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }

    /// Ready suggestions, most heavy time first.
    public var suggestions: [WorkloadSuggestion] {
        tracks.filter { $0.value.heavy >= Self.suggestAfter }
            .map { WorkloadSuggestion(name: $0.key, heavySeconds: $0.value.heavy, peakCPU: $0.value.peak, lastSeen: $0.value.lastSeen) }
            .sorted { $0.heavySeconds > $1.heavySeconds }
    }

    /// Stop suggesting a name now (added or dismissed); it can come back if it stays heavy.
    public mutating func forget(_ name: String) { tracks[name] = nil }
}

extension ThermalConfig {
    /// Every process name any workload rule lists, lowercased.
    public var knownWorkloadNames: Set<String> {
        Set(effectiveWorkloads.flatMap { $0.processes.map(WorkloadDetector.key) })
    }

    /// Suggestions still worth showing: not dismissed and not added since.
    public func openSuggestions(_ all: [WorkloadSuggestion]) -> [WorkloadSuggestion] {
        let known = knownWorkloadNames, dismissed = Set(dismissedSuggestions ?? [])
        return all.filter { !known.contains($0.name) && !dismissed.contains($0.name) }
    }

    /// Adds `name` to the "Learned" rule for `modifier` (created on first use; enabled).
    public mutating func addLearnedWorkload(_ name: String, modifier: String) {
        var rules = effectiveWorkloads
        let id = "learned-" + modifier
        if let i = rules.firstIndex(where: { $0.id == id }) {
            if !rules[i].processes.map(WorkloadDetector.key).contains(WorkloadDetector.key(name)) { rules[i].processes.append(name) }
            rules[i].enabled = true
        } else {
            let modName = self.modifier(modifier)?.name ?? modifier
            rules.append(WorkloadRule(id: id, name: "Learned: \(modName)", processes: [name], minCPUPercent: WorkloadLearner.heavyCPU,
                                      sustainSeconds: 5, releaseSeconds: 15, modifier: modifier))
        }
        workloads = rules
        dismissedSuggestions?.removeAll { $0 == name }
    }

    public mutating func dismissSuggestion(_ name: String) {
        var d = dismissedSuggestions ?? []
        if !d.contains(name) { d.append(name) }
        dismissedSuggestions = Array(d.suffix(500))
    }
}
