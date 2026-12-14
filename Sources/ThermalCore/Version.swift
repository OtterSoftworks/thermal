// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

/// Thermal's version, shared by the daemon, fanctl and the app so they can tell when they don't
/// match (e.g. only the app was rebuilt). Kept equal to the VERSION file by a test.
public enum ThermalVersion {
    public static let current = "0.3.0"

    /// A note for users when the daemon runs another version than this client (nil when they
    /// match, or for a daemon too old to report its version… which is a mismatch as well).
    public static func mismatch(daemon: String?) -> String? {
        guard daemon != current else { return nil }
        return "The Thermal daemon is version \(daemon ?? "older than 0.3"), this is \(current). "
            + "Reinstall Thermal (the .pkg or Scripts/install.sh) so they match."
    }
}
