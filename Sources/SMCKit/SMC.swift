// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import CSMC
import Foundation

// MARK: - FourCC helpers

public enum FourCC {
    public static func encode(_ s: String) -> UInt32 {
        var v: UInt32 = 0
        for b in s.utf8.prefix(4) { v = (v << 8) | UInt32(b) }
        return v
    }

    public static func decode(_ v: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((v >> $0) & 0xFF) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - Errors

public enum SMCError: Error, CustomStringConvertible {
    case openFailed(kern_return_t)
    case ioKit(key: String, kern_return_t)
    case smc(key: String, result: UInt8)
    case unsupportedType(key: String, type: String)
    case sizeMismatch(key: String, expected: Int, got: Int)

    public var description: String {
        switch self {
        case .openFailed(let kr): "Could not open AppleSMC (kr=0x\(String(UInt32(bitPattern: kr), radix: 16)))"
        case .ioKit(let k, let kr):
            kr == kIOReturnNotPrivileged
                ? "\(k): not privileged (run as root)"
                : "\(k): IOKit error 0x\(String(UInt32(bitPattern: kr), radix: 16))"
        case .smc(let k, let r): "\(k): SMC result 0x\(String(r, radix: 16))\(r == 0x84 ? " (key not found)" : "")"
        case .unsupportedType(let k, let t): "\(k): unsupported type '\(t)'"
        case .sizeMismatch(let k, let e, let g): "\(k): size mismatch (expected \(e), got \(g))"
        }
    }
}

// MARK: - Values

public struct SMCKeyInfo: Sendable, Hashable {
    public let size: Int
    public let type: String
    public let attributes: UInt8
}

public struct SMCValue: Sendable {
    public let key: String
    public let info: SMCKeyInfo
    public let bytes: [UInt8]

    /// Numeric interpretation of the raw bytes, if the type is a known numeric type.
    public var doubleValue: Double? { SMCCodec.decode(bytes, type: info.type) }

    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined(separator: " ") }
}

/// Encodes and decodes SMC data types.
/// Apple Silicon uses little-endian `flt `; legacy integer and fixed-point types are big-endian.
public enum SMCCodec {
    public static func decode(_ b: [UInt8], type: String) -> Double? {
        func be(_ n: Int) -> UInt64? {
            guard b.count >= n else { return nil }
            return b.prefix(n).reduce(0) { ($0 << 8) | UInt64($1) }
        }
        switch type {
        case "flt ":
            guard b.count >= 4 else { return nil }
            let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            return Double(Float(bitPattern: bits))
        case "ui8 ", "flag": return be(1).map { Double($0) }
        case "ui16": return be(2).map { Double($0) }
        case "ui32": return be(4).map { Double($0) }
        case "ui64": return be(8).map { Double($0) }
        case "si8 ": return be(1).map { Double(Int8(bitPattern: UInt8($0))) }
        case "si16": return be(2).map { Double(Int16(bitPattern: UInt16($0))) }
        case "si32": return be(4).map { Double(Int32(bitPattern: UInt32($0))) }
        default:
            // fpXY (unsigned) / spXY (signed) fixed point, Y = fraction bits in hex, 2 bytes.
            guard type.count == 4, type.hasPrefix("fp") || type.hasPrefix("sp"),
                  let last = type.last, let frac = Int(String(last), radix: 16), let raw = be(2) else { return nil }
            let scale = Double(1 << frac)
            return type.hasPrefix("sp") ? Double(Int16(bitPattern: UInt16(raw))) / scale : Double(raw) / scale
        }
    }

    public static func encode(_ value: Double, type: String, size: Int) -> [UInt8]? {
        func be(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).reversed().map { UInt8((v >> (8 * UInt64($0))) & 0xFF) } }
        let out: [UInt8]?
        switch type {
        case "flt ":
            let bits = Float(value).bitPattern
            out = [0, 8, 16, 24].map { UInt8((bits >> UInt32($0)) & 0xFF) }
        case "ui8 ", "flag": out = be(UInt64(max(0, min(255, value.rounded()))), 1)
        case "ui16": out = be(UInt64(max(0, min(65535, value.rounded()))), 2)
        case "ui32": out = be(UInt64(max(0, value.rounded())), 4)
        default:
            guard type.count == 4, type.hasPrefix("fp"), let last = type.last, let frac = Int(String(last), radix: 16) else { return nil }
            out = be(UInt64(max(0, value * Double(1 << frac)).rounded()), 2)
        }
        guard let out, out.count == size else { return nil }
        return out
    }
}

// MARK: - SMC connection

/// A connection to the AppleSMC user client. Reads work for any user; writes need root.
/// Not thread-safe: use from one thread/actor.
public final class SMC {
    private let conn: io_connect_t
    private var infoCache: [UInt32: SMCKeyInfo] = [:]

    public init() throws {
        var c: io_connect_t = 0
        let kr = csmc_open(&c)
        guard kr == KERN_SUCCESS else { throw SMCError.openFailed(kr) }
        conn = c
    }

    deinit { csmc_close(conn) }

    public func keyInfo(_ key: String) throws -> SMCKeyInfo {
        let k = FourCC.encode(key)
        if let cached = infoCache[k] { return cached }
        var raw = CSMCKeyInfo()
        try check(key, csmc_key_info(conn, k, &raw))
        let info = SMCKeyInfo(size: Int(raw.dataSize), type: FourCC.decode(raw.dataType), attributes: raw.attributes)
        infoCache[k] = info
        return info
    }

    public func exists(_ key: String) -> Bool { (try? keyInfo(key)) != nil }

    public func read(_ key: String) throws -> SMCValue {
        let info = try keyInfo(key)
        var raw = CSMCKeyInfo(dataSize: UInt32(info.size), dataType: FourCC.encode(info.type), attributes: info.attributes)
        var buf = [UInt8](repeating: 0, count: 32)
        try buf.withUnsafeMutableBufferPointer { p in
            guard let base = p.baseAddress else { throw SMCError.sizeMismatch(key: key, expected: 32, got: 0) }
            try check(key, csmc_read(conn, FourCC.encode(key), &raw, base))
        }
        return SMCValue(key: key, info: info, bytes: Array(buf.prefix(info.size)))
    }

    public func readDouble(_ key: String) throws -> Double {
        let v = try read(key)
        guard let d = v.doubleValue else { throw SMCError.unsupportedType(key: key, type: v.info.type) }
        return d
    }

    /// On a crash, zero these keys in order (see `csmc_crash_guard_install`). Keys that don't
    /// exist are skipped.
    public func installCrashGuard(zeroing keys: [String]) {
        var codes: [UInt32] = [], sizes: [UInt32] = []
        for key in keys {
            guard let info = try? keyInfo(key) else { continue }
            codes.append(FourCC.encode(key))
            sizes.append(UInt32(info.size))
        }
        csmc_crash_guard_install(conn, codes, sizes, Int32(codes.count))
    }

    /// Zero a key on a best-effort basis, ignoring errors (missing key, wrong size).
    public func zero(_ key: String) {
        guard let info = try? keyInfo(key) else { return }
        try? write(key, bytes: [UInt8](repeating: 0, count: info.size))
    }

    public func write(_ key: String, bytes: [UInt8]) throws {
        let info = try keyInfo(key)
        guard bytes.count == info.size else { throw SMCError.sizeMismatch(key: key, expected: info.size, got: bytes.count) }
        try check(key, csmc_write(conn, FourCC.encode(key), bytes, UInt32(bytes.count)))
    }

    /// Writes a numeric value, encoded according to the key's own type.
    public func write(_ key: String, value: Double) throws {
        let info = try keyInfo(key)
        guard let bytes = SMCCodec.encode(value, type: info.type, size: info.size) else {
            throw SMCError.unsupportedType(key: key, type: info.type)
        }
        try write(key, bytes: bytes)
    }

    /// Batch-reads 'flt ' keys with no per-key allocation. NaN marks a failed read.
    public func readFloats(_ codes: [UInt32], into values: inout [Double]) {
        precondition(values.count >= codes.count)
        codes.withUnsafeBufferPointer { k in
            values.withUnsafeMutableBufferPointer { v in
                csmc_read_flt_batch(conn, k.baseAddress, Int32(codes.count), v.baseAddress)
            }
        }
    }

    public func keyCount() throws -> Int { Int(try readDouble("#KEY")) }

    public func key(at index: Int) throws -> String {
        var k: UInt32 = 0
        try check("#\(index)", csmc_key_at_index(conn, UInt32(index), &k))
        return FourCC.decode(k)
    }

    public func allKeys() throws -> [String] {
        try (0..<keyCount()).compactMap { try? key(at: $0) }
    }

    private func check(_ key: String, _ s: CSMCStatus) throws {
        guard s.kr == KERN_SUCCESS else { throw SMCError.ioKit(key: key, s.kr) }
        guard s.smcResult == 0 else { throw SMCError.smc(key: key, result: s.smcResult) }
    }
}

// MARK: - HID thermal sensors

public struct HIDTemperature: Sendable {
    public let name: String
    public let celsius: Double
}

public enum HIDThermal {
    public static func read() -> [HIDTemperature] {
        var buf = [CSMCHIDTemp](repeating: CSMCHIDTemp(), count: 256)
        let n = Int(csmc_hid_temperatures(&buf, Int32(buf.count)))
        guard n > 0 else { return [] }
        return buf.prefix(n).map { t in
            let name = withUnsafeBytes(of: t.name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            return HIDTemperature(name: name, celsius: t.celsius)
        }
    }
}

/// Hang protection for the daemon (see `csmc_watchdog_start`): uses the crash guard's keys.
public enum Watchdog {
    public static func start(timeout seconds: Double) { csmc_watchdog_start(seconds) }
    public static func beat() { csmc_watchdog_beat() }
    public static func pause(_ paused: Bool) { csmc_watchdog_pause(paused) }
}

/// The SMC operations fan control needs: implemented by `SMC`, and by a fake in tests.
public protocol FanSMC: AnyObject {
    func exists(_ key: String) -> Bool
    func readDouble(_ key: String) throws -> Double
    func write(_ key: String, value: Double) throws
    /// Best effort, errors ignored.
    func zero(_ key: String)
    func installCrashGuard(zeroing keys: [String])
}

extension SMC: FanSMC {}
