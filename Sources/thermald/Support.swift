import Foundation
import IOKit
import IOKit.pwr_mgt
import SMCKit
import ThermalCore
import os

// MARK: - Logging (unified log + stdout, which launchd redirects to /Library/Logs/Thermal)

enum Log {
    private static let logger = Logger(subsystem: "local.thermal", category: "daemon")
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func info(_ s: String) { logger.info("\(s, privacy: .public)"); emit("INFO", s) }
    static func notice(_ s: String) { logger.notice("\(s, privacy: .public)"); emit("NOTE", s) }
    static func error(_ s: String) { logger.error("\(s, privacy: .public)"); emit("ERR ", s) }

    private static func emit(_ level: String, _ s: String) {
        print("\(stamp.string(from: Date())) \(level) \(s)")
    }
}

// MARK: - Sleep / wake

/// Calls `onSleep` before the system sleeps (fans are released) and `onWake` after it wakes.
final class PowerObserver {
    // iokit_common_msg() values (macros that are not imported into Swift).
    private static let canSystemSleep: UInt32 = 0xE000_0270
    private static let systemWillSleep: UInt32 = 0xE000_0280
    private static let systemHasPoweredOn: UInt32 = 0xE000_0300

    private var rootPort: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var port: IONotificationPortRef?
    private let onSleep: () -> Void
    private let onWake: () -> Void

    init(onSleep: @escaping () -> Void, onWake: @escaping () -> Void) {
        self.onSleep = onSleep
        self.onWake = onWake
    }

    func start() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(ctx, &port, { ctx, _, type, arg in
            guard let ctx else { return }
            Unmanaged<PowerObserver>.fromOpaque(ctx).takeUnretainedValue().handle(type: type, arg: arg)
        }, &notifier)
        guard rootPort != 0, let port else {
            Log.error("power: IORegisterForSystemPower failed; sleep/wake will not be handled")
            return
        }
        IONotificationPortSetDispatchQueue(port, .main)
    }

    private func handle(type: UInt32, arg: UnsafeMutableRawPointer?) {
        switch type {
        case Self.canSystemSleep:
            IOAllowPowerChange(rootPort, Int(bitPattern: arg))
        case Self.systemWillSleep:
            onSleep()
            IOAllowPowerChange(rootPort, Int(bitPattern: arg))
        case Self.systemHasPoweredOn:
            onWake()
        default:
            break
        }
    }
}

// MARK: - Config store

enum ConfigStore {
    static func load() -> ThermalConfig {
        let url = ThermalService.configURL
        guard let data = try? Data(contentsOf: url) else {
            Log.info("config: none at \(url.path), using defaults")
            save(.default)
            return .default
        }
        do {
            var config = try ThermalJSON.decoder().decode(ThermalConfig.self, from: data)
            if config.migrate() {
                Log.info("config: migrated to version \(config.version)")
                save(config)
            }
            return config
        } catch {
            let backup = url.deletingPathExtension().appendingPathExtension("invalid.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
            Log.error("config: unreadable (\(error)); moved to \(backup.lastPathComponent), using defaults")
            save(.default)
            return .default
        }
    }

    static func save(_ config: ThermalConfig) {
        let url = ThermalService.configURL
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ThermalJSON.encoder(pretty: true).encode(config).write(to: url, options: .atomic)
        } catch {
            Log.error("config: saving failed: \(error)")
        }
    }
}

// MARK: - Manual state

/// Fan pins and hand-switched modifiers, kept across daemon restarts (reinstall, crash) but not
/// across a reboot, so a forgotten pin does not follow into a new session.
struct ManualState: Codable {
    var bootTime: Double
    var overrides: [Int: FanMode]
    /// Modifier id → absolute end time (reference-date seconds), nil = until switched off.
    var modifiers: [String: Double?]

    static let url = URL(fileURLWithPath: "/Library/Application Support/Thermal/state.json")

    static func currentBootTime() -> Double {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &tv, &size, nil, 0)
        return Double(tv.tv_sec)
    }

    static func load() -> ManualState? {
        guard let data = try? Data(contentsOf: url),
              let s = try? ThermalJSON.decoder().decode(ManualState.self, from: data) else { return nil }
        guard s.bootTime == currentBootTime() else {
            Log.info("manual state: from an earlier boot, starting clean")
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return s
    }

    func save() {
        if overrides.isEmpty && modifiers.isEmpty {
            try? FileManager.default.removeItem(at: Self.url)
            return
        }
        do {
            try ThermalJSON.encoder().encode(self).write(to: Self.url, options: .atomic)
        } catch {
            Log.error("manual state: saving failed: \(error)")
        }
    }
}

// MARK: - Authorization

/// Read access is open to everyone; changes need root or an admin user.
func isAdmin(uid: uid_t) -> Bool {
    if uid == 0 { return true }
    guard let pw = getpwuid(uid) else { return false }
    var groups = [Int32](repeating: 0, count: 256)
    var count = Int32(groups.count)
    guard getgrouplist(pw.pointee.pw_name, Int32(bitPattern: pw.pointee.pw_gid), &groups, &count) != -1 else { return false }
    return groups.prefix(Int(count)).contains(80) // 80 = admin
}
