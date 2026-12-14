// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import ThermalCore

struct DaemonError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Async XPC client for thermald. Keeps one connection and transparently reconnects when the
/// daemon restarts (launchd relaunches it; the next call simply opens a new connection).
final class DaemonClient: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?

    /// Called (on a background queue) with each pushed summary.
    var onSummary: (@Sendable (ThermalSummary) -> Void)?
    /// Called when the connection to the daemon breaks (daemon restarted or gone); subscribers
    /// must subscribe again.
    var onDisconnect: (@Sendable () -> Void)?

    private func makeProxy(onError: @escaping (Error) -> Void) -> ThermalDaemonXPC? {
        lock.lock()
        defer { lock.unlock() }
        if connection == nil {
            let c = NSXPCConnection(machServiceName: ThermalService.daemonLabel, options: .privileged)
            c.remoteObjectInterface = NSXPCInterface(with: ThermalDaemonXPC.self)
            c.exportedInterface = NSXPCInterface(with: ThermalClientXPC.self)
            c.exportedObject = SummaryReceiver { [weak self] in self?.onSummary?($0) }
            c.invalidationHandler = { [weak self] in
                self?.dropConnection()
                self?.onDisconnect?()
            }
            c.interruptionHandler = { [weak self] in self?.onDisconnect?() }
            c.resume()
            connection = c
        }
        return connection?.remoteObjectProxyWithErrorHandler(onError) as? ThermalDaemonXPC
    }

    private func dropConnection() {
        lock.lock()
        connection = nil
        lock.unlock()
    }

    /// Runs one XPC call, resuming exactly once (reply or error, whichever comes first).
    private func call<T: Sendable>(_ body: @escaping (ThermalDaemonXPC, @escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            let finish: @Sendable (Result<T, Error>) -> Void = { result in
                if once.claim() { continuation.resume(with: result) }
            }
            guard let proxy = makeProxy(onError: { error in
                finish(.failure(DaemonError(message: Self.describe(error))))
            }) else {
                finish(.failure(DaemonError(message: "Could not create a connection to the Thermal daemon.")))
                return
            }
            body(proxy, finish)
            // A daemon that is wedged (or a reply that never comes) must not hang the app.
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                finish(.failure(DaemonError(message: "The Thermal daemon did not answer in time.")))
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && (ns.code == 4097 || ns.code == 4099) {
            return "The Thermal daemon is not running. Reinstall Thermal (the .pkg or Scripts/install.sh); `fanctl doctor` shows details."
        }
        return ns.localizedDescription
    }

    func status(detail: Bool) async throws -> ThermalStatus {
        let data: Data? = try await call { proxy, finish in
            proxy.status(detail: detail) { finish(.success($0)) }
        }
        guard let data else { throw DaemonError(message: "The daemon is starting…") }
        return try ThermalJSON.decoder().decode(ThermalStatus.self, from: data)
    }

    func history(seconds: Double, maxPoints: Int) async throws -> HistoryReply {
        let data: Data? = try await call { proxy, finish in
            proxy.history(seconds: seconds, maxPoints: maxPoints) { finish(.success($0)) }
        }
        guard let data else { throw DaemonError(message: "No history yet") }
        return try ThermalJSON.decoder().decode(HistoryReply.self, from: data)
    }

    @discardableResult
    func perform(_ request: ThermalRequest) async throws -> Data? {
        let payload = try ThermalJSON.encoder().encode(request)
        return try await call { proxy, finish in
            proxy.perform(payload) { data, message in
                if let message { finish(.failure(DaemonError(message: message))) } else { finish(.success(data)) }
            }
        }
    }

    /// Subscribes to summary pushes; replies with the current summary.
    func subscribe() async throws -> ThermalSummary {
        let data: Data? = try await call { proxy, finish in
            proxy.subscribe { finish(.success($0)) }
        }
        guard let data else { throw DaemonError(message: "The daemon is starting…") }
        return try ThermalJSON.decoder().decode(ThermalSummary.self, from: data)
    }

    func config() async throws -> ThermalConfig {
        guard let data = try await perform(.getConfig) else { throw DaemonError(message: "Empty config") }
        return try ThermalJSON.decoder().decode(ThermalConfig.self, from: data)
    }
}

private final class SummaryReceiver: NSObject, ThermalClientXPC {
    private let handler: (ThermalSummary) -> Void
    init(_ handler: @escaping (ThermalSummary) -> Void) { self.handler = handler }

    func summaryChanged(_ summary: Data) {
        if let s = try? ThermalJSON.decoder().decode(ThermalSummary.self, from: summary) { handler(s) }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
