// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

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
    private var listenedCameras: [CMIOObjectID] = []

    /// Whether any enabled rule looks at apps; app switches are only reported then.
    private let watchesApps: () -> Bool

    init(watchesApps: @escaping () -> Bool, send: @escaping (UserContext) -> Void) {
        self.send = send
        self.watchesApps = watchesApps
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification] {
            tokens.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.changed() }
            })
        }
        // After sleep the daemon's copy may be stale (> 10 min): report right away.
        tokens.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.report(force: true) }
        })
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
        let apps = watchesApps()
        var running = Set<String>()
        for app in NSWorkspace.shared.runningApplications where apps && app.activationPolicy == .regular {
            if let id = app.bundleIdentifier { running.insert(id) }
            if let name = app.localizedName { running.insert(name) }
        }
        u.runningApps = running
        if apps, let front = NSWorkspace.shared.frontmostApplication {
            u.frontmostApp = [front.bundleIdentifier, front.localizedName].compactMap { $0 }
        }
        u.externalDisplays = NSScreen.screens.filter { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return CGDisplayIsBuiltin(id) == 0
        }.count
        u.inCall = microphoneInUse() || cameraInUse()
        return u
    }

    // MARK: Microphones (CoreAudio)

    private static var runningSomewhere = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static var inputStreams = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreams,
        mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)

    /// Listener blocks per input device, kept so they can be removed when a device goes away.
    private var inputListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]

    /// Every device with at least one input stream (built-in, USB, Bluetooth headsets…).
    private func inputDevices() -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &Self.devicesAddress, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &Self.devicesAddress, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { id in
            var streamsSize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(id, &Self.inputStreams, 0, nil, &streamsSize) == noErr && streamsSize > 0
        }
    }

    private func listenToAudio() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectAddPropertyListenerBlock(system, &Self.devicesAddress, .main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.syncInputListeners()
                self?.changed()
            }
        }
        AudioObjectAddPropertyListenerBlock(system, &Self.processListAddress, .main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.syncProcessListeners()
                self?.changed()
            }
        }
        syncInputListeners()
        syncProcessListeners()
    }

    // Per process (macOS 14+): which apps are actually recording. Unlike the device-wide
    // "running", this is not fooled by an in/out interface that is only playing audio.
    private static var processListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static var processRunningInput = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyIsRunningInput,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static var processPID = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyPID,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    private var processListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]

    /// Audio client processes other than this app; nil if the list can't be read.
    private func audioProcesses() -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &Self.processListAddress, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &Self.processListAddress, 0, nil, &size, &ids) == noErr else { return nil }
        let me = getpid()
        return ids.filter { id in
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            return AudioObjectGetPropertyData(id, &Self.processPID, 0, nil, &pidSize, &pid) != noErr || pid != me
        }
    }

    private func syncProcessListeners() {
        let current = Set(audioProcesses() ?? [])
        for (id, block) in processListeners where !current.contains(id) {
            AudioObjectRemovePropertyListenerBlock(id, &Self.processRunningInput, .main, block)
            processListeners[id] = nil
        }
        for id in current where processListeners[id] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.changed() }
            }
            if AudioObjectAddPropertyListenerBlock(id, &Self.processRunningInput, .main, block) == noErr {
                processListeners[id] = block
            }
        }
    }

    private func syncInputListeners() {
        let current = Set(inputDevices())
        for (id, block) in inputListeners where !current.contains(id) {
            AudioObjectRemovePropertyListenerBlock(id, &Self.runningSomewhere, .main, block)
            inputListeners[id] = nil
        }
        for id in current where inputListeners[id] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.changed() }
            }
            if AudioObjectAddPropertyListenerBlock(id, &Self.runningSomewhere, .main, block) == noErr {
                inputListeners[id] = block
            }
        }
    }

    /// Another app is recording from a microphone. Per process when the system offers it;
    /// otherwise any input device running (device-wide, so an in/out interface that only plays
    /// audio would count too).
    private func microphoneInUse() -> Bool {
        if let processes = audioProcesses() {
            return processes.contains { id in
                var running: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                return AudioObjectGetPropertyData(id, &Self.processRunningInput, 0, nil, &size, &running) == noErr && running != 0
            }
        }
        return inputDevices().contains { id in
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(id, &Self.runningSomewhere, 0, nil, &size, &running) == noErr && running != 0
        }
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
