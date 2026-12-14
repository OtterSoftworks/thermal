// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import ThermalCore

// Editing automation rules: the rule detail, its condition editors and pickers.

/// Editable automation rule: conditions (all must hold, each marked with whether it holds now),
/// the action, priority. Edits are a draft until Save.
struct RuleDetail: View {
    @Environment(AppModel.self) private var model
    @Binding var error: String?
    let stored: AutomationRule
    let select: (String) -> Void
    private let draftState: State<AutomationRule>

    init(rule: AutomationRule, error: Binding<String?>, select: @escaping (String) -> Void) {
        stored = rule
        self.select = select
        _error = error
        draftState = State(wrappedValue: rule)
    }

    private var draft: AutomationRule { draftState.wrappedValue }
    private var d: Binding<AutomationRule> { draftState.projectedValue }
    private var builtIn: AutomationRule? { BuiltIn.rules.first { $0.id == stored.id } }

    var body: some View {
        content.tracksUnsavedEdit(key: "r:" + stored.id, name: draft.name, dirty: draft != stored)
    }

    @ViewBuilder private var content: some View {
        let c = model.config
        let matching = model.status?.matchingRules?.contains(stored.id) == true
        let holds = model.status?.conditionHolds?[stored.id]
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        TextField("Name", text: d.name).textFieldStyle(.plain).font(.title2.bold())
                        if matching { StatusBadge(text: "matching now") }
                        Toggle("", isOn: d.enabled).toggleStyle(.switch).labelsHidden()
                    }
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(draft.conditions.enumerated()), id: \.offset) { i, cond in
                                HStack {
                                    // Marks reflect the saved rule; edited conditions show once saved.
                                    holdMark(cond == stored.conditions[safe: i] ? holds.flatMap { i < $0.count ? $0[i] : nil } : nil)
                                    ConditionEditor(condition: Binding(get: { draft.conditions[i] },
                                                                       set: { d.wrappedValue.conditions[i] = $0 }))
                                    Spacer()
                                    Button { d.wrappedValue.conditions.remove(at: i) } label: { Image(systemName: "minus.circle") }
                                        .buttonStyle(.borderless)
                                }
                            }
                            Menu("Add condition") {
                                ForEach(ConditionKind.allCases, id: \.self) { k in
                                    Button(k.title) { d.wrappedValue.conditions.append(k.make()) }
                                }
                            }
                            .fixedSize()
                            if draft.conditions.isEmpty {
                                Text("A rule without conditions never matches.").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(4)
                    } label: { Label("When all of these hold", systemImage: "checklist") }

                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Picker("", selection: actionKind) {
                                    Text("Use profile").tag("profile")
                                    Text("Switch on modifier").tag("modifier")
                                }
                                .labelsHidden().fixedSize()
                                Picker("", selection: actionTarget) {
                                    if case .profile = draft.action {
                                        ForEach(c?.profiles ?? []) { Text($0.name).tag($0.id) }
                                    } else {
                                        ForEach(c?.modifiers ?? []) { Text($0.name).tag($0.id) }
                                    }
                                }
                                .labelsHidden().fixedSize()
                                Spacer()
                                Button("Open") {
                                    switch draft.action {
                                    case .profile(let id): select("p:" + id)
                                    case .modifier(let id): select("m:" + id)
                                    }
                                }
                            }
                            switch draft.action {
                            case .profile:
                                HStack {
                                    Text("Priority")
                                    Stepper(value: d.priority, in: 0...100, step: 5) { Text("\(draft.priority)").monospacedDigit() }
                                    Text("When several profile rules match, the highest priority wins. Picking a profile yourself overrides rules until the situation changes.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            case .modifier(let id):
                                if let m = c?.modifier(id) {
                                    Text("Stacks with other modifiers; its cooldown applies when the rule stops matching.")
                                        .font(.caption).foregroundStyle(.secondary)
                                    ModifierEffectPreview(modifier: m)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(4)
                    } label: { Label("Then", systemImage: "arrow.turn.down.right") }

                    if draft.conditions.contains(where: \.needsUserContext) {
                        Label("Apps, calls and displays are reported by the Thermal app; with it closed for 10 minutes these conditions count as not holding.",
                              systemImage: "info.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                if builtIn == nil {
                    Button("Delete rule", role: .destructive) { delete() }
                } else if let b = builtIn, draft != b {
                    Button("Reset to default") { d.wrappedValue = b }
                }
                Spacer()
                if draft != stored { Button("Revert") { d.wrappedValue = stored } }
                Button("Save") { save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft == stored)
            }
            .padding(12)
        }
    }

    private func holdMark(_ v: Bool?) -> some View {
        Group {
            switch v {
            case true?: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Holds now")
            case false?: Image(systemName: "circle").foregroundStyle(.secondary).help("Does not hold now")
            case nil: Image(systemName: "questionmark.circle").foregroundStyle(.secondary).help("Unknown: needs the app's report")
            }
        }
        .frame(width: 18)
    }

    private var actionKind: Binding<String> {
        Binding(get: { if case .profile = draft.action { "profile" } else { "modifier" } },
                set: { kind in
                    let c = model.config
                    d.wrappedValue.action = kind == "profile"
                        ? .profile(c?.profiles.first?.id ?? "balanced")
                        : .modifier(c?.modifiers.first { $0.id != BuiltIn.boost.id }?.id ?? "build")
                })
    }

    private var actionTarget: Binding<String> {
        Binding(get: {
                    switch draft.action { case .profile(let id), .modifier(let id): id }
                },
                set: { id in
                    if case .profile = draft.action { d.wrappedValue.action = .profile(id) } else { d.wrappedValue.action = .modifier(id) }
                })
    }

    private func save() {
        let r = draft
        Task {
            do {
                try await model.updateConfig { c in
                    var rules = c.effectiveRules
                    if let i = rules.firstIndex(where: { $0.id == r.id }) { rules[i] = r } else { rules.append(r) }
                    c.rules = rules
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func delete() {
        let id = stored.id
        Task {
            do {
                try await model.updateConfig { c in c.rules = c.effectiveRules.filter { $0.id != id } }
                select("")
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// The kinds of condition, for the "Add condition" menu.
enum ConditionKind: CaseIterable {
    case onBattery, onPower, batteryBelow, lowPowerMode, thermalPressure, lidClosed, externalDisplay, inCall,
         appRunning, appFrontmost, timeWindow

    var title: String {
        switch self {
        case .onBattery: "On battery"
        case .onPower: "On power adapter"
        case .batteryBelow: "Battery below …"
        case .lowPowerMode: "Low Power Mode on"
        case .thermalPressure: "macOS thermal pressure …"
        case .lidClosed: "Lid closed"
        case .externalDisplay: "External display connected"
        case .inCall: "Camera or microphone in use"
        case .appRunning: "App running …"
        case .appFrontmost: "App in front …"
        case .timeWindow: "Time of day …"
        }
    }

    func make() -> Condition {
        switch self {
        case .onBattery: .onBattery
        case .onPower: .onPower
        case .batteryBelow: .batteryBelow(percent: 20)
        case .lowPowerMode: .lowPowerMode
        case .thermalPressure: .thermalPressure(atLeast: 2)
        case .lidClosed: .lidClosed
        case .externalDisplay: .externalDisplay
        case .inCall: .inCall
        case .appRunning: .appRunning([])
        case .appFrontmost: .appFrontmost([])
        case .timeWindow: .timeWindow(fromMinute: 22 * 60, toMinute: 8 * 60)
        }
    }
}

/// One condition, with inline controls for its parameters.
struct ConditionEditor: View {
    @Environment(AppModel.self) private var model
    @Binding var condition: Condition

    var body: some View {
        switch condition {
        case .batteryBelow(let p):
            HStack {
                Text("Battery below")
                Stepper(value: Binding(get: { p }, set: { condition = .batteryBelow(percent: $0) }), in: 5...95, step: 5) {
                    Text("\(Int(p)) %").monospacedDigit()
                }
            }
        case .thermalPressure(let level):
            HStack {
                Text("macOS thermal pressure")
                Picker("", selection: Binding(get: { level }, set: { condition = .thermalPressure(atLeast: $0) })) {
                    Text("fair").tag(1); Text("serious").tag(2); Text("critical").tag(3)
                }
                .labelsHidden().fixedSize()
                Text("or higher")
            }
        case .appRunning(let apps):
            AppListEditor(prefix: "Running:", apps: apps) { condition = .appRunning($0) }
        case .appFrontmost(let apps):
            AppListEditor(prefix: "In front:", apps: apps) { condition = .appFrontmost($0) }
        case .timeWindow(let from, let to):
            HStack {
                Text("Between")
                TimePicker(minute: from) { condition = .timeWindow(fromMinute: $0, toMinute: to) }
                Text("and")
                TimePicker(minute: to) { condition = .timeWindow(fromMinute: from, toMinute: $0) }
            }
        default:
            Text(condition.description.prefix(1).uppercased() + condition.description.dropFirst())
        }
    }
}

/// Apps as removable chips plus a menu of the apps running now (names or bundle ids both work).
struct AppListEditor: View {
    @Environment(AppModel.self) private var model
    let prefix: String
    let apps: [String]
    let set: ([String]) -> Void
    private let typedState = State(wrappedValue: "")

    var body: some View {
        HStack(spacing: 6) {
            Text(prefix)
            ForEach(apps, id: \.self) { app in
                HStack(spacing: 2) {
                    Text(app).font(.callout)
                    Button { set(apps.filter { $0 != app }) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.secondary.opacity(0.15)))
            }
            Menu {
                ForEach(runningApps(), id: \.self) { name in
                    Button(name) { if !apps.contains(name) { set(apps + [name]) } }
                }
            } label: { Image(systemName: "plus") }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Add an app that is running now")
            TextField("or type a name", text: typedState.projectedValue)
                .frame(width: 120)
                .onSubmit {
                    let t = typedState.wrappedValue.trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty, !apps.contains(t) { set(apps + [t]) }
                    typedState.wrappedValue = ""
                }
        }
    }

    private func runningApps() -> [String] {
        Array(Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}

/// Hour:minute picker on 15-minute steps.
struct TimePicker: View {
    let minute: Int
    let set: @MainActor (Int) -> Void

    var body: some View {
        // A closure literal, not `set:` itself: converting the stored function to Binding's
        // setter type crashes Swift 6.3's IR generation (CI, Xcode 26.6).
        Picker("", selection: Binding(get: { minute - minute % 15 }, set: { set($0) })) {
            ForEach(Array(stride(from: 0, to: 24 * 60, by: 15)), id: \.self) { m in
                Text(String(format: "%02d:%02d", m / 60, m % 60)).tag(m)
            }
        }
        .labelsHidden().fixedSize()
    }
}
