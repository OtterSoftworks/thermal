// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation

/// Time for intervals (delays, cooldowns, boost expiry, timeouts): the wall-clock time at
/// process start plus the time elapsed since, counted with `mach_continuous_time` (keeps
/// running during sleep). Values are in seconds since the reference date like
/// `Date().timeIntervalSinceReferenceDate`, but setting the clock (or NTP stepping it) does not
/// move them, so a backward step can't stall a delay or extend a boost.
/// Time-of-day decisions (rule time windows) must keep using the real clock.
public enum MonotonicClock {
    private static let anchor: (wall: Double, ticks: UInt64) = (Date().timeIntervalSinceReferenceDate, mach_continuous_time())
    private static let secondsPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

    /// Seconds since the reference date, monotonic.
    public static var now: Double {
        let a = anchor
        return a.wall + Double(mach_continuous_time() &- a.ticks) * secondsPerTick
    }

    /// `now` as a Date, for APIs that take one.
    public static var date: Date { Date(timeIntervalSinceReferenceDate: now) }
}
