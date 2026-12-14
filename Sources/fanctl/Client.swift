// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import ThermalCore

struct ClientError: Error, CustomStringConvertible {
    let description: String
}

/// Holds an XPC reply. The synchronous proxy runs the reply before the call returns, but on
/// XPC's own thread, so the value is handed over under a lock.
private final class ReplyBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Synchronous XPC client for thermald.
enum DaemonClient {
    private static func withProxy<T>(_ body: (ThermalDaemonXPC) -> T) throws -> T {
        let conn = NSXPCConnection(machServiceName: ThermalService.daemonLabel, options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: ThermalDaemonXPC.self)
        conn.resume()
        defer { conn.invalidate() }
        var xpcError: Error?
        guard let proxy = conn.synchronousRemoteObjectProxyWithErrorHandler({ xpcError = $0 }) as? ThermalDaemonXPC else {
            throw ClientError(description: "could not create XPC proxy")
        }
        let result = body(proxy)
        if let xpcError {
            throw ClientError(description: "thermald is not reachable (\(xpcError.localizedDescription)). Is it installed? Reinstall Thermal (the .pkg or Scripts/install.sh); the log is /Library/Logs/Thermal/thermald.log")
        }
        return result
    }

    static func status(detail: Bool = false) throws -> ThermalStatus {
        let box = ReplyBox<Data?>(nil)
        try withProxy { $0.status(detail: detail) { box.value = $0 } }
        guard let data = box.value else { throw ClientError(description: "daemon has no status yet; try again in a second") }
        return try ThermalJSON.decoder().decode(ThermalStatus.self, from: data)
    }

    static func history(seconds: Double, maxPoints: Int) throws -> HistoryReply {
        let box = ReplyBox<Data?>(nil)
        try withProxy { $0.history(seconds: seconds, maxPoints: maxPoints) { box.value = $0 } }
        guard let data = box.value else { throw ClientError(description: "no history yet") }
        return try ThermalJSON.decoder().decode(HistoryReply.self, from: data)
    }

    @discardableResult
    static func perform(_ request: ThermalRequest) throws -> Data? {
        let payload = try ThermalJSON.encoder().encode(request)
        let box = ReplyBox<(Data?, String?)>((nil, nil))
        try withProxy { $0.perform(payload) { box.value = ($0, $1) } }
        let result = box.value
        if let message = result.1 { throw ClientError(description: message) }
        return result.0
    }
}
