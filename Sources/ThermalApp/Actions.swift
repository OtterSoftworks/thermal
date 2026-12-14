import AppKit
import Carbon.HIToolbox
import SwiftUI
import ThermalCore
import UserNotifications

// MARK: - Actions

/// Everything the app can be told to do from outside: thermal:// URLs (Shortcuts "Open URL",
/// `open thermal://…`, Raycast/Alfred) and global hotkeys.
enum AppAction: Equatable {
    case boostToggle
    case boost(minutes: Double?) // nil = stop
    case nextProfile
    case profile(String)
    case modifier(String, on: Bool, minutes: Double?)
    case clearPins
    case open(Page?)

    /// thermal://boost[?minutes=15] · thermal://boost/off · thermal://boost/toggle
    /// thermal://profile/<id> · thermal://profile/next
    /// thermal://modifier/<id>/on[?minutes=30] · thermal://modifier/<id>/off
    /// thermal://pins/clear · thermal://open[/overview|sensors|control|settings]
    init?(url: URL) {
        guard url.scheme?.lowercased() == "thermal" else { return nil }
        let parts = ([url.host].compactMap { $0 } + url.pathComponents.filter { $0 != "/" }).map { $0.lowercased() }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let rawMinutes = query.first { $0.name == "minutes" }?.value
        let minutes = rawMinutes.flatMap(Double.init)
        if rawMinutes != nil {
            guard let m = minutes, m.isFinite, m > 0, m <= 24 * 60 else { return nil } // 1 min … 24 h
        }
        switch parts.first {
        case "boost":
            switch parts.dropFirst().first {
            case nil, "on": self = .boost(minutes: minutes ?? 15)
            case "off", "stop": self = .boost(minutes: nil)
            case "toggle": self = .boostToggle
            default: return nil
            }
        case "profile":
            guard parts.count == 2 else { return nil }
            self = parts[1] == "next" ? .nextProfile : .profile(parts[1])
        case "modifier", "mod":
            guard parts.count == 3, parts[2] == "on" || parts[2] == "off" else { return nil }
            self = .modifier(parts[1], on: parts[2] == "on", minutes: minutes)
        case "pins":
            guard parts.dropFirst().first == "clear" else { return nil }
            self = .clearPins
        case "open", nil:
            self = .open(parts.dropFirst().first.flatMap { Page(rawValue: $0) })
        default:
            return nil
        }
    }

    /// Only opening the window is harmless; everything else changes the fans.
    var changesFans: Bool {
        if case .open = self { return false }
        return true
    }

    /// Links from other apps and web pages may change the fans only when the user allows it.
    static var linksAllowed: Bool {
        get { UserDefaults.standard.bool(forKey: "allowLinkControl") }
        set { UserDefaults.standard.set(newValue, forKey: "allowLinkControl") }
    }

    @MainActor
    func perform(model: AppModel, openWindow: (Page?) -> Void) {
        switch self {
        case .boostToggle:
            let on = model.summary?.boosting ?? false
            model.boost(seconds: on ? nil : 900)
        case .boost(let minutes):
            model.boost(seconds: minutes.map { $0 * 60 })
        case .nextProfile:
            guard let profiles = model.config?.profiles, !profiles.isEmpty else { return }
            let current = model.summary?.profileID ?? model.config?.activeProfile
            let i = profiles.firstIndex { $0.id == current } ?? -1
            model.setProfile(profiles[(i + 1) % profiles.count].id)
        case .profile(let id):
            model.setProfile(id)
        case .modifier(let id, let on, let minutes):
            model.setModifier(id, on: on, seconds: minutes.map { $0 * 60 })
        case .clearPins:
            model.clearOverrides()
        case .open(let page):
            openWindow(page)
        }
    }
}

// MARK: - Hotkeys

/// A key combination stored as Carbon key code + Carbon modifier flags.
struct HotKey: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    var display: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + HotKey.keyName(keyCode)
    }

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// From an NSEvent (key down in the recorder). Needs at least one of ⌃⌥⌘ to be global.
    init?(event: NSEvent) {
        let f = event.modifierFlags
        var m: UInt32 = 0
        if f.contains(.control) { m |= UInt32(controlKey) }
        if f.contains(.option) { m |= UInt32(optionKey) }
        if f.contains(.shift) { m |= UInt32(shiftKey) }
        if f.contains(.command) { m |= UInt32(cmdKey) }
        guard m & UInt32(controlKey | optionKey | cmdKey) != 0 else { return nil }
        self.init(keyCode: UInt32(event.keyCode), modifiers: m)
    }

    static func keyName(_ code: UInt32) -> String {
        let names: [Int: String] = [
            kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E", kVK_ANSI_F: "F",
            kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
            kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R",
            kVK_ANSI_S: "S", kVK_ANSI_T: "T", kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
            kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z", kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
            kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
            kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
            kVK_Space: "Space", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_LeftArrow: "←", kVK_RightArrow: "→",
            kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".",
        ]
        return names[Int(code)] ?? "key \(code)"
    }
}

/// The actions that can have a hotkey, with their defaults.
enum HotKeyAction: String, CaseIterable, Identifiable {
    case boost, nextProfile, open
    var id: String { rawValue }

    var title: String {
        switch self {
        case .boost: "Boost on / off (15 min)"
        case .nextProfile: "Next profile"
        case .open: "Open Thermal"
        }
    }

    var action: AppAction {
        switch self {
        case .boost: .boostToggle
        case .nextProfile: .nextProfile
        case .open: .open(nil)
        }
    }

    var defaultKey: HotKey? {
        let mods = UInt32(controlKey | optionKey | cmdKey)
        switch self {
        case .boost: return HotKey(keyCode: UInt32(kVK_ANSI_B), modifiers: mods)
        case .nextProfile: return HotKey(keyCode: UInt32(kVK_ANSI_P), modifiers: mods)
        case .open: return nil
        }
    }
}

/// Registers global hotkeys with Carbon's RegisterEventHotKey: works without Accessibility
/// permission and costs nothing until a key is pressed.
@MainActor
final class HotKeyCenter {
    static let shared = HotKeyCenter()
    var onPress: ((HotKeyAction) -> Void)?
    private var refs: [HotKeyAction: EventHotKeyRef] = [:]
    private var handlerInstalled = false
    private static let defaultsKey = "hotkeys"

    /// Stored keys; a missing entry means "default", an explicit null means "none".
    func key(for action: HotKeyAction) -> HotKey? {
        let stored = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) ?? [:]
        guard let value = stored[action.rawValue] else { return action.defaultKey }
        guard let d = value as? [String: Int] else { return nil }
        return HotKey(keyCode: UInt32(d["keyCode"] ?? 0), modifiers: UInt32(d["modifiers"] ?? 0))
    }

    func set(_ key: HotKey?, for action: HotKeyAction) {
        var stored = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) ?? [:]
        stored[action.rawValue] = key.map { ["keyCode": Int($0.keyCode), "modifiers": Int($0.modifiers)] } ?? "none"
        UserDefaults.standard.set(stored, forKey: Self.defaultsKey)
        registerAll()
    }

    func registerAll() {
        installHandler()
        for ref in refs.values { UnregisterEventHotKey(ref) }
        refs.removeAll()
        for (n, action) in HotKeyAction.allCases.enumerated() {
            guard let key = key(for: action) else { continue }
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x5448_524D), id: UInt32(n)) // 'THRM'
            if RegisterEventHotKey(key.keyCode, key.modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                refs[action] = ref
            }
        }
    }

    /// True when the key is registered (false: taken by another app or none set).
    func isRegistered(_ action: HotKeyAction) -> Bool { refs[action] != nil }

    private func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let index = Int(id.id)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard HotKeyAction.allCases.indices.contains(index) else { return }
                    HotKeyCenter.shared.onPress?(HotKeyAction.allCases[index])
                }
            }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

// MARK: - Notifications

/// Optional notifications, driven by the daemon's pushed summary (no extra polling).
enum NotificationKind: String, CaseIterable, Identifiable {
    case emergency, pressure, conflict, autoModifier, ruleProfile
    var id: String { rawValue }

    var title: String {
        switch self {
        case .emergency: "Emergency cooling (all fans to max)"
        case .pressure: "macOS thermal pressure serious or higher"
        case .conflict: "Another fan tool starts fighting over the fans"
        case .autoModifier: "A workload or rule switches a modifier on"
        case .ruleProfile: "A rule changes the profile"
        }
    }

    var defaultOn: Bool { self == .emergency || self == .pressure || self == .conflict }
}

@MainActor
final class Notifier {
    private var last: ThermalSummary?
    private var authorized = false

    func isOn(_ kind: NotificationKind) -> Bool {
        UserDefaults.standard.object(forKey: "notify." + kind.rawValue) as? Bool ?? kind.defaultOn
    }

    func set(_ kind: NotificationKind, on: Bool) {
        UserDefaults.standard.set(on, forKey: "notify." + kind.rawValue)
        if on { requestAuthorization() }
    }

    func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in self.authorized = granted }
        }
    }

    private var conflictNotified: [String: Date] = [:]

    func handle(_ s: ThermalSummary) {
        defer { last = s }
        guard let old = last else { return } // nothing to compare with on the first summary
        if isOn(.emergency), s.emergency, !old.emergency {
            post("Emergency cooling", "Temperature reached the safety limit; all fans are at maximum.", sound: true)
        }
        if isOn(.pressure), (s.pressure ?? 0) >= 2, (old.pressure ?? 0) < 2 {
            post("Thermal pressure \((s.pressure ?? 0) >= 3 ? "critical" : "serious")",
                 "macOS is limiting performance to manage heat.", sound: false)
        }
        if isOn(.conflict), let c = s.conflicts, !c.isEmpty, c != (old.conflicts ?? []) {
            // Entries come and go (an overwrite seen, then not): each one notifies at most
            // once per 30 minutes.
            let now = Date()
            let fresh = c.filter { now.timeIntervalSince(conflictNotified[$0] ?? .distantPast) > 1800 }
            if !fresh.isEmpty {
                for entry in c { conflictNotified[entry] = now }
                post("Another fan tool is active", c.joined(separator: ", ") + ". Quit it so the two don't fight over the fans.", sound: false)
            }
        }
        if isOn(.autoModifier) {
            let new = Set(s.autoModifiers ?? []).subtracting(old.autoModifiers ?? [])
            for name in new.sorted() { post("\(name) on", "Switched on automatically.", sound: false) }
        }
        if isOn(.ruleProfile), s.profileID != old.profileID, let rule = s.profileRule {
            post("Profile changed", "Rule “\(rule)” switched the profile.", sound: false)
        }
    }

    private func post(_ title: String, _ body: String, sound: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

// MARK: - Settings UI

struct HotKeySettings: View {
    private let tick = State(wrappedValue: 0) // forces a refresh after changes
    private let recording = State<HotKeyAction?>(wrappedValue: nil)
    private let monitor = State<Any?>(wrappedValue: nil)

    var body: some View {
        // swiftlint:disable:next redundant_discardable_let
        let _ = tick.wrappedValue // reading it makes the view redraw every tick (`_ =` isn't allowed in a ViewBuilder)
        ForEach(HotKeyAction.allCases) { action in
            let key = HotKeyCenter.shared.key(for: action)
            HStack {
                Text(action.title)
                Spacer()
                if recording.wrappedValue == action {
                    Text("Press keys (with ⌃, ⌥ or ⌘)… Esc cancels").foregroundStyle(.secondary)
                } else if let key {
                    Text(key.display).monospaced()
                    if !HotKeyCenter.shared.isRegistered(action) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                            .help("Taken by another app or macOS")
                    }
                } else {
                    Text("none").foregroundStyle(.secondary)
                }
                Button(recording.wrappedValue == action ? "Cancel" : "Record") { toggleRecording(action) }
                if key != nil { Button("Clear") { HotKeyCenter.shared.set(nil, for: action); tick.wrappedValue += 1 } }
            }
        }
        Text("Global: they work in any app. Saved in this Mac's user settings.").font(.caption).foregroundStyle(.secondary)
            // Leaving Settings (or closing the window) mid-recording must not leave the key
            // monitor swallowing every key press in the app.
            .onDisappear { if recording.wrappedValue != nil || monitor.wrappedValue != nil { stop() } }
    }

    private func toggleRecording(_ action: HotKeyAction) {
        if let m = monitor.wrappedValue { NSEvent.removeMonitor(m); monitor.wrappedValue = nil }
        if recording.wrappedValue == action { recording.wrappedValue = nil; return }
        recording.wrappedValue = action
        monitor.wrappedValue = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) {
                stop()
                return nil
            }
            guard let key = HotKey(event: event) else { return nil }
            HotKeyCenter.shared.set(key, for: action)
            stop()
            return nil
        }
    }

    private func stop() {
        if let m = monitor.wrappedValue { NSEvent.removeMonitor(m) }
        monitor.wrappedValue = nil
        recording.wrappedValue = nil
        tick.wrappedValue += 1
    }
}

struct NotificationSettings: View {
    @Environment(AppModel.self) private var model
    private let tick = State(wrappedValue: 0)

    var body: some View {
        // swiftlint:disable:next redundant_discardable_let
        let _ = tick.wrappedValue // reading it makes the view redraw every tick (`_ =` isn't allowed in a ViewBuilder)
        ForEach(NotificationKind.allCases) { kind in
            Toggle(kind.title, isOn: Binding(get: { model.notifier.isOn(kind) },
                                             set: { model.notifier.set(kind, on: $0); tick.wrappedValue += 1 }))
        }
        Text("Sent by this app from what the daemon pushes; nothing extra runs in the background.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

struct ShortcutsHelp: View {
    private let examples: [(String, String)] = [
        ("thermal://boost?minutes=15", "Boost (thermal://boost/off stops it)"),
        ("thermal://profile/silent", "Switch profile (or profile/next)"),
        ("thermal://modifier/build/on?minutes=30", "Modifier on, optionally timed"),
        ("thermal://pins/clear", "Clear fan pins"),
        ("thermal://open/control", "Open a page"),
    ]

    private let tick = State(wrappedValue: 0)

    var body: some View {
        // swiftlint:disable:next redundant_discardable_let
        let _ = tick.wrappedValue // reading it makes the view redraw every tick (`_ =` isn't allowed in a ViewBuilder)
        Toggle("Allow thermal:// links to change the fans", isOn: Binding(
            get: { AppAction.linksAllowed },
            set: { AppAction.linksAllowed = $0; tick.wrappedValue += 1 }))
        Text("Any app or web page can open a link, so this is off by default; thermal://open always works. Safety overrides whatever a link sets. fanctl needs an administrator account instead.")
            .font(.caption).foregroundStyle(.secondary)
        Text("In Shortcuts, use “Open URLs” with one of these (works in Focus and personal automations), or “Run Shell Script” with fanctl.")
            .font(.caption).foregroundStyle(.secondary)
        ForEach(examples, id: \.0) { url, what in
            HStack {
                Text(url).monospaced().textSelection(.enabled)
                Spacer()
                Text(what).font(.caption).foregroundStyle(.secondary)
                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url, forType: .string) } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless).help("Copy")
            }
        }
    }
}
