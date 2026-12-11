import AppKit
import CoreAudio
import CoreMediaIO
import ThermalCore

/// Watches the user session for automation rules, using change notifications only (no polling):
/// apps launching, quitting and coming to the front (NSWorkspace), screens changing, and the
/// microphone or a camera starting or stopping (CoreAudio / CoreMediaIO property listeners).
/// Reports to the daemon when something changed (coalesced to one report per second) plus a
/// refresh every 5 minutes so the daemon knows the report is still current.
@MainActor
final class ContextObserver {
    private let send: (UserContext) -> Void
    private var last: UserContext?
    private var pending = false
    private var tokens: [NSObjectProtocol] = []
    private var heartbeat: Timer?
    private var listenedInput: AudioObjectID = 0
    private var listenedCameras: [CMIOObjectID] = []

    init(send: @escaping (UserContext) -> Void) {
        self.send = send
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification] {
            tokens.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.changed() }
            })
        }
        tokens.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                             object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.changed() }
        })
        listenToAudio()
        listenToCameras()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.report(force: true) }
        }
        heartbeat?.tolerance = 30
        report(force: true)
    }

    /// Sends the current context again (e.g. after the daemon restarted).
    func resend() { report(force: true) }

    private func changed() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = false
                self?.report(force: false)
            }
        }
    }

    private func report(force: Bool) {
        let c = current()
        if force || c != last {
            last = c
            send(c)
        }
    }

    private func current() -> UserContext {
        var u = UserContext()
        var running = Set<String>()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier { running.insert(id) }
            if let name = app.localizedName { running.insert(name) }
        }
        u.runningApps = running
        if let front = NSWorkspace.shared.frontmostApplication {
            u.frontmostApp = [front.bundleIdentifier, front.localizedName].compactMap { $0 }
        }
        u.externalDisplays = NSScreen.screens.filter { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return CGDisplayIsBuiltin(id) == 0
        }.count
        u.inCall = microphoneInUse() || cameraInUse()
        return u
    }

    // MARK: Microphone (CoreAudio)

    private static var runningSomewhere = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static var defaultInput = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    private func defaultInputDevice() -> AudioObjectID {
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &Self.defaultInput, 0, nil, &size, &id)
        return id
    }

    private func listenToAudio() {
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.defaultInput, .main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.listenToInputDevice()
                self?.changed()
            }
        }
        listenToInputDevice()
    }

    private func listenToInputDevice() {
        let id = defaultInputDevice()
        guard id != 0, id != listenedInput else { return }
        listenedInput = id
        AudioObjectAddPropertyListenerBlock(id, &Self.runningSomewhere, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.changed() }
        }
    }

    private func microphoneInUse() -> Bool {
        let id = defaultInputDevice()
        guard id != 0 else { return false }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &Self.runningSomewhere, 0, nil, &size, &running) == noErr && running != 0
    }

    // MARK: Cameras (CoreMediaIO)

    private static var cmioDevices = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    private static var cmioRunning = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard))

    private func cameras() -> [CMIOObjectID] {
        var size: UInt32 = 0
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        guard CMIOObjectGetPropertyDataSize(system, &Self.cmioDevices, 0, nil, &size) == 0, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &Self.cmioDevices, 0, nil, size, &used, &ids) == 0 else { return [] }
        return ids
    }

    private func listenToCameras() {
        CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &Self.cmioDevices, .main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.listenToCameraDevices()
                self?.changed()
            }
        }
        listenToCameraDevices()
    }

    private func listenToCameraDevices() {
        for id in cameras() where !listenedCameras.contains(id) {
            listenedCameras.append(id)
            CMIOObjectAddPropertyListenerBlock(id, &Self.cmioRunning, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.changed() }
            }
        }
    }

    private func cameraInUse() -> Bool {
        cameras().contains { id in
            var running: UInt32 = 0
            var used: UInt32 = 0
            return CMIOObjectGetPropertyData(id, &Self.cmioRunning, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &running) == 0
                && running != 0
        }
    }
}
