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

final class ConnectionHandler: NSObject, ThermalDaemonXPC {
    private let uid: uid_t
    private weak var connection: NSXPCConnection?
    init(connection: NSXPCConnection) {
        self.uid = connection.effectiveUserIdentifier
        self.connection = connection
    }

    func subscribe(reply: @escaping (Data?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let connection = self?.connection else { reply(nil); return }
            reply(daemon.addSubscriber(connection))
        }
    }

    func status(detail: Bool, reply: @escaping (Data?) -> Void) {
        // Learn-mode suggestions can name other users' tools (from their command lines):
        // administrators only, like every change.
        let admin = isAdmin(uid: uid)
        DispatchQueue.main.async { reply(daemon.statusData(detail: detail, includeSuggestions: admin)) }
    }

    func history(seconds: Double, maxPoints: Int, reply: @escaping (Data?) -> Void) {
        DispatchQueue.main.async { reply(daemon.historyData(seconds: seconds, maxPoints: maxPoints)) }
    }

    func perform(_ request: Data, reply: @escaping (Data?, String?) -> Void) {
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
        c.invalidationHandler = { [weak c] in
            guard let c else { return }
            DispatchQueue.main.async { daemon.removeSubscriber(c) }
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
dispatchMain()
