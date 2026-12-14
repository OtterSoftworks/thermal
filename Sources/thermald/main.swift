import Foundation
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

/// XPC calls arrive on the connection's private queue; all daemon work hops to the main queue.
/// Sendable: `uid` never changes and `connection` is only a weak reference read on main.
final class ConnectionHandler: NSObject, ThermalDaemonXPC, @unchecked Sendable {
    private let uid: uid_t
    private weak var connection: NSXPCConnection?
    init(connection: NSXPCConnection) {
        self.uid = connection.effectiveUserIdentifier
        self.connection = connection
    }

    func subscribe(reply: @escaping @Sendable (Data?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let connection = self?.connection else { reply(nil); return }
            reply(daemon.addSubscriber(connection))
        }
    }

    func status(detail: Bool, reply: @escaping @Sendable (Data?) -> Void) {
        // Learn-mode suggestions can name other users' tools (from their command lines):
        // administrators only, like every change.
        let admin = isAdmin(uid: uid)
        DispatchQueue.main.async { reply(daemon.statusData(detail: detail, includeSuggestions: admin)) }
    }

    func history(seconds: Double, maxPoints: Int, reply: @escaping @Sendable (Data?) -> Void) {
        DispatchQueue.main.async { reply(daemon.historyData(seconds: seconds, maxPoints: maxPoints)) }
    }

    func perform(_ request: Data, reply: @escaping @Sendable (Data?, String?) -> Void) {
        let decoded: ThermalRequest
        do {
            decoded = try ThermalJSON.decoder().decode(ThermalRequest.self, from: request)
        } catch {
            reply(nil, "malformed request: \(error)")
            return
        }
        if case .getConfig = decoded {} else if !isAdmin(uid: uid) {
            reply(nil, "not authorized: changes require an administrator account")
            return
        }
        DispatchQueue.main.async {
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

let listenerDelegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: ThermalService.daemonLabel)
listener.delegate = listenerDelegate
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
