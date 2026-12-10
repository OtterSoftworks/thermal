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
    init(uid: uid_t) { self.uid = uid }

    func status(detail: Bool, reply: @escaping (Data?) -> Void) {
        DispatchQueue.main.async { reply(daemon.statusData(detail: detail)) }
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
        c.exportedObject = ConnectionHandler(uid: c.effectiveUserIdentifier)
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
