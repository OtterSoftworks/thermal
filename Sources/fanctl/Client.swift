import Foundation
import ThermalCore

struct ClientError: Error, CustomStringConvertible {
    let description: String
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
            throw ClientError(description: "thermald is not reachable (\(xpcError.localizedDescription)). Is it installed? Run Scripts/install.sh")
        }
        return result
    }

    static func status(detail: Bool = false) throws -> ThermalStatus {
        var data: Data?
        try withProxy { $0.status(detail: detail) { data = $0 } }
        guard let data else { throw ClientError(description: "daemon has no status yet; try again in a second") }
        return try ThermalJSON.decoder().decode(ThermalStatus.self, from: data)
    }

    static func history(seconds: Double, maxPoints: Int) throws -> HistoryReply {
        var data: Data?
        try withProxy { $0.history(seconds: seconds, maxPoints: maxPoints) { data = $0 } }
        guard let data else { throw ClientError(description: "no history yet") }
        return try ThermalJSON.decoder().decode(HistoryReply.self, from: data)
    }

    @discardableResult
    static func perform(_ request: ThermalRequest) throws -> Data? {
        let payload = try ThermalJSON.encoder().encode(request)
        var result: (Data?, String?) = (nil, nil)
        try withProxy { $0.perform(payload) { result = ($0, $1) } }
        if let message = result.1 { throw ClientError(description: message) }
        return result.0
    }
}
