// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Security
import ThermalCore

// thermald: root LaunchDaemon that owns the fans. See docs/DESIGN.md §3.

setvbuf(stdout, nil, _IOLBF, 0)

guard geteuid() == 0 else {
    fputs("thermald must run as root (it is installed as a LaunchDaemon).\n", stderr)
    exit(1)
}

let daemon: Daemon
do {
    daemon = try Daemon()
} catch {
    Log.error("startup failed: \(error)")
    exit(1)
}

// MARK: XPC

/// Limits requests waiting for the main queue, where the control loop runs: no client can
/// queue up a backlog that delays the ticks (and the emergency guard). Per connection, and in
/// total for non-administrators (so they can't crowd out an admin's changes).
final class RequestGate: @unchecked Sendable {
    static let shared = RequestGate()
    static let maxPerConnection = 4
    static let maxNonAdmin = 32
    private let lock = NSLock()
    private var perConnection: [ObjectIdentifier: Int] = [:]
    private var nonAdmin = 0

    func enter(_ id: ObjectIdentifier, admin: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard perConnection[id, default: 0] < Self.maxPerConnection, admin || nonAdmin < Self.maxNonAdmin else { return false }
        perConnection[id, default: 0] += 1
        if !admin { nonAdmin += 1 }
        return true
    }

    func leave(_ id: ObjectIdentifier, admin: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let n = perConnection[id, default: 1] - 1
        perConnection[id] = n > 0 ? n : nil
        if !admin { nonAdmin -= 1 }
    }
}

/// Hands a non-Sendable reference to the main queue (the connection is only used there).
struct UncheckedBox<T>: @unchecked Sendable { let value: T }

/// Largest request accepted (a full config is a few KB).
let maxRequestBytes = 256 * 1024
/// Non-administrators may only send `getConfig`, which is tiny: anything bigger is refused
/// before it is decoded.
let maxNonAdminRequestBytes = 256

/// XPC calls arrive on the connection's private queue; all daemon work hops to the main queue.
/// Sendable: `uid` never changes and `connection` is only a weak reference read on main.
final class ConnectionHandler: NSObject, ThermalDaemonXPC, @unchecked Sendable {
    private let uid: uid_t
    private weak var connection: NSXPCConnection?
    init(connection: NSXPCConnection) {
        self.uid = connection.effectiveUserIdentifier
        self.admin = isAdmin(uid: connection.effectiveUserIdentifier)
        self.connection = connection
    }

    /// Group membership checked once per connection.
    private let admin: Bool

    /// Runs `work` on the main queue, unless this client already has too many requests waiting.
    private func onMain(rejected: () -> Void, _ work: @escaping @MainActor @Sendable () -> Void) {
        let id = ObjectIdentifier(self), admin = admin
        guard RequestGate.shared.enter(id, admin: admin) else { rejected(); return }
        DispatchQueue.main.async {
            defer { RequestGate.shared.leave(id, admin: admin) }
            work()
        }
    }

    func subscribe(reply: @escaping @Sendable (Data?) -> Void) {
        let connection = connection.map { UncheckedBox(value: $0) }
        onMain(rejected: { reply(nil) }) {
            guard let connection = connection?.value else { reply(nil); return }
            reply(daemon.addSubscriber(connection))
        }
    }

    func status(detail: Bool, reply: @escaping @Sendable (Data?) -> Void) {
        // Learn-mode suggestions can name other users' tools (from their command lines):
        // administrators only, like every change.
        let admin = admin
        onMain(rejected: { reply(nil) }) { reply(daemon.statusData(detail: detail, includeSuggestions: admin)) }
    }

    func history(seconds: Double, maxPoints: Int, reply: @escaping @Sendable (Data?) -> Void) {
        onMain(rejected: { reply(nil) }) { reply(daemon.historyData(seconds: seconds, maxPoints: maxPoints)) }
    }

    func perform(_ request: Data, reply: @escaping @Sendable (Data?, String?) -> Void) {
        guard request.count <= (admin ? maxRequestBytes : maxNonAdminRequestBytes) else {
            reply(nil, admin ? "request too large" : "not authorized: changes require an administrator account")
            return
        }
        let decoded: ThermalRequest
        do {
            decoded = try ThermalJSON.decoder().decode(ThermalRequest.self, from: request)
        } catch {
            // Most likely a newer client (an unknown request) talking to an older daemon.
            reply(nil, "the daemon (version \(ThermalVersion.current)) does not understand this request; "
                + "reinstall Thermal so the app, fanctl and the daemon match")
            return
        }
        if case .getConfig = decoded {} else if !admin {
            reply(nil, "not authorized: changes require an administrator account")
            return
        }
        onMain(rejected: { reply(nil, "too many requests; try again") }) {
            do { reply(try daemon.handle(decoded), nil) } catch { reply(nil, "\(error)") }
        }
    }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: ThermalDaemonXPC.self)
        c.exportedObject = ConnectionHandler(connection: c)
        c.remoteObjectInterface = NSXPCInterface(with: ThermalClientXPC.self)
        let id = ObjectIdentifier(c)
        c.invalidationHandler = {
            DispatchQueue.main.async { daemon.removeSubscriber(id) }
        }
        c.resume()
        return true
    }
}

/// The Team ID this daemon is signed with (nil for ad-hoc / source builds).
func ownTeamID() -> String? {
    var code: SecCode?
    var staticCode: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any] else { return nil }
    return dict[kSecCodeInfoTeamIdentifier as String] as? String
}

let listenerDelegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: ThermalService.daemonLabel)
listener.delegate = listenerDelegate
// Signed releases accept only clients signed by the same team (the app and fanctl from the same
// package), so another program running as an admin can't drive the fans or fake the user's
// context. Source builds are ad-hoc signed and have no team: any local client may connect, with
// changes still limited to administrators.
if let team = ownTeamID(), team.allSatisfy({ $0.isLetter || $0.isNumber }) {
    listener.setConnectionCodeSigningRequirement("anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"")
    Log.info("clients must be signed by team \(team)")
}

listener.resume()

// MARK: Signals: always hand the fans back before exiting

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        daemon.shutdown(reason: "signal \(sig)")
        Log.info("exiting")
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

// MARK: Sleep / wake

let power = PowerObserver(onSleep: { daemon.willSleep() }, onWake: { daemon.didWake() })
power.start()

daemon.start()
// Run the main run loop on the main thread, not dispatchMain(): that exits the main thread and
// drains the main queue on a worker thread (Swift 6 then flags every @MainActor call) and never
// services run loop sources added to the main run loop (the power source notification).
// The port keeps run() from returning (and spinning) when no other source is attached.
RunLoop.main.add(NSMachPort(), forMode: .default)
RunLoop.main.run()
