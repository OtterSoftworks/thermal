// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Charts
import SwiftUI
import ThermalCore
import UniformTypeIdentifiers

// MARK: - Control page

/// One place for everything that decides the fans: base profiles, the modifiers stacked on top,
/// the workload detection and the rules that switch them. Left: collapsible categories (like
/// Sensors), filtered by the universal search. Right: the selected item. Top: what is driving
/// the fans right now. Profile edits happen on a draft and reach the daemon only on Save.
struct ControlPage: View {
    @Environment(AppModel.self) private var model
    // No @State macro without Xcode (see MainWindow).
    private let selectionState = State<String?>(wrappedValue: nil)
    private var selection: String? { selectionState.wrappedValue }
    private let errorState = State<String?>(wrappedValue: nil)
    private let collapsedState = State<Set<String>>(wrappedValue: [])

    /// Selection tags: "p:<profile>", "m:<modifier>", "r:<rule>".
    private var selected: String { selection ?? "p:" + (model.status?.profileID ?? "balanced") }
    private var selectedProfileID: String? { selected.hasPrefix("p:") ? String(selected.dropFirst(2)) : nil }

    var body: some View {
        VStack(spacing: 0) {
            NowDrivingStrip { tag in model.navigate { selectionState.wrappedValue = tag } }
                // Fix the selection once, so a rule or hotkey switching profiles doesn't swap
                // the editor (and its unsaved draft) underneath you.
                .onAppear { if selection == nil { selectionState.wrappedValue = "p:" + (model.status?.profileID ?? "balanced") } }
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    list
                    Divider()
                    profileActions
                }
                .frame(minWidth: 230, maxWidth: 300)
                detail.frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .alert("Couldn't save", isPresented: Binding(get: { errorState.wrappedValue != nil },
                                                     set: { if !$0 { errorState.wrappedValue = nil } })) {
            Button("OK") {}
        } message: { Text(errorState.wrappedValue ?? "") }
    }

    // MARK: List

    private func expanded(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !model.search.isEmpty || !collapsedState.wrappedValue.contains(id) },
            set: { open in
                if open { collapsedState.wrappedValue.remove(id) } else { collapsedState.wrappedValue.insert(id) }
            })
    }

    private var list: some View {
        let q = model.search
        let c = model.config
        let modName = { (id: String) in c?.modifier(id)?.name ?? id }
        let profName = { (id: String) in c?.profile(id)?.name ?? id }
        let profiles = (c?.profiles ?? []).filter { searchMatches(q, profileSearchFields($0)) }
        let builtIn = profiles.filter { isBuiltIn($0.id) }, own = profiles.filter { !isBuiltIn($0.id) }
        let allWorkloads = c?.effectiveWorkloads ?? []
        // A modifier matches on its own text or on any workload that triggers it.
        let mods = (c?.modifiers ?? []).filter { m in
            searchMatches(q, AutomationSearch.fields(m))
                || allWorkloads.contains { $0.modifier == m.id && searchMatches(q, AutomationSearch.fields($0, modifierName: m.name)) }
        }
        let rules = (c?.effectiveRules ?? [])
            .filter { searchMatches(q, AutomationSearch.fields($0, profileName: profName, modifierName: modName)) }
            .sorted { $0.priority > $1.priority }
        let matching = Set(model.status?.matchingRules ?? [])
        let onMods = Set(model.status?.modifiers.map(\.id) ?? [])

        // Leaving an editor with unsaved changes asks first (the List shows the new row only
        // once the change goes through).
        let selectionBinding = Binding<String?>(
            get: { selectionState.wrappedValue },
            set: { new in
                guard new != selectionState.wrappedValue else { return }
                model.navigate { selectionState.wrappedValue = new }
            })
        return List(selection: selectionBinding) {
            if !builtIn.isEmpty || !own.isEmpty {
                Section(isExpanded: expanded("profiles")) {
                    ForEach(builtIn + own) { p in
                        ListRow(title: p.name, symbol: p.symbol, dim: false,
                                status: p.id == model.status?.profileID ? "active" : nil,
                                note: isBuiltIn(p.id) ? nil : "yours")
                            .tag("p:" + p.id)
                    }
                } header: { SectionHeader(title: "Profiles", detail: "base · one at a time") }
            }
            if !mods.isEmpty {
                Section(isExpanded: expanded("modifiers")) {
                    ForEach(mods) { m in
                        ListRow(title: m.name, symbol: m.maxPercent != nil ? "speaker.wave.1" : "plus.square.on.square",
                                dim: false, status: onMods.contains(m.id) ? "on" : nil,
                                note: triggerNote(m, workloads: allWorkloads, rules: c?.effectiveRules ?? []))
                            .tag("m:" + m.id)
                    }
                } header: { SectionHeader(title: "Modifiers", detail: "stack on the profile") }
            }
            if !rules.isEmpty {
                Section(isExpanded: expanded("rules")) {
                    ForEach(rules) { r in
                        ListRow(title: r.name, symbol: "wand.and.stars", dim: !r.enabled,
                                status: matching.contains(r.id) ? "matching" : nil, note: nil)
                            .tag("r:" + r.id)
                    }
                } header: { SectionHeader(title: "Rules", detail: "\(rules.filter(\.enabled).count) of \(rules.count) on") }
            }
            suggestedSection(query: q)
        }
        .listStyle(.sidebar)
    }

    /// Learn mode: busy processes no workload rule knows.
    @ViewBuilder private func suggestedSection(query: String) -> some View {
        let suggestions: [WorkloadSuggestion] = (model.status?.suggestions ?? []).filter { searchMatches(query, [$0.name]) }
        if !suggestions.isEmpty {
            Section(isExpanded: expanded("suggested")) {
                ForEach(suggestions) { (s: WorkloadSuggestion) in
                    ListRow(title: s.name, symbol: "lightbulb", dim: false, status: nil,
                            note: "busy " + formatDuration(s.heavySeconds))
                        .tag("s:" + s.name)
                }
            } header: { SectionHeader(title: "Suggested", detail: "busy, unknown to detection") }
        }
    }

    private var profileActions: some View {
        let id = selectedProfileID
        return HStack(spacing: 4) {
            Button { model.navigate { duplicate(id) } } label: { Image(systemName: "plus.square.on.square") }
                .help("Duplicate the selected profile").disabled(id == nil)
            Button { model.navigate { delete(id) } } label: { Image(systemName: "minus") }
                .help("Delete (your own profiles only, not the active one)")
                .disabled(id.map { deleteBlocker($0) != nil } ?? true)
            Button { model.navigate { newRule() } } label: { Image(systemName: "wand.and.stars") }
                .help("New automation rule")
            Spacer()
            Menu {
                Button("Import profile…") { model.navigate { importProfile() } }
                Button("Export selected profile…") { exportProfile(id) }.disabled(id == nil)
            } label: { Image(systemName: "square.and.arrow.up.on.square") }
                .menuStyle(.borderlessButton).fixedSize()
        }
        .buttonStyle(.borderless)
        .padding(6)
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        let key = String(selected.dropFirst(2))
        let c = model.config
        switch selected.prefix(2) {
        case "p:":
            if let p = c?.profile(key) {
                ProfileEditor(stored: p, error: errorState.projectedValue)
                    .id(p) // fresh draft whenever the stored profile changes (switch or save)
                    .environment(\.curveOverlay, activeOverlay(for: p))
            } else { placeholder }
        case "m:":
            if let m = c?.modifier(key) {
                ModifierDetail(modifier: m, error: errorState.projectedValue) { selectionState.wrappedValue = $0 }.id(m)
            } else { placeholder }
        case "r:":
            if let r = c?.effectiveRules.first(where: { $0.id == key }) {
                RuleDetail(rule: r, error: errorState.projectedValue) { selectionState.wrappedValue = $0.isEmpty ? nil : $0 }.id(r)
            } else { placeholder }
        case "s:":
            if let s = model.status?.suggestions?.first(where: { $0.name == key }) {
                SuggestionDetail(suggestion: s) { selectionState.wrappedValue = $0 }
            } else {
                placeholder
            }
        default:
            placeholder
        }
    }

    private func newRule() {
        let r = AutomationRule(id: "rule-" + UUID().uuidString.prefix(8).lowercased(), name: "New rule", enabled: false,
                               priority: 60, conditions: [.onBattery], action: .profile(BuiltIn.silent.id))
        save { $0.rules = $0.effectiveRules + [r] }
        selectionState.wrappedValue = "r:" + r.id
    }

    /// "auto" when detection or a rule can switch the modifier on.
    private func triggerNote(_ m: Modifier, workloads: [WorkloadRule], rules: [AutomationRule]) -> String? {
        let w = workloads.filter { $0.modifier == m.id && $0.enabled }.count
        let r = rules.filter { if case .modifier(let id) = $0.action { return id == m.id && $0.enabled } else { return false } }.count
        return w + r > 0 ? "auto" : nil
    }

    private var placeholder: some View {
        ContentUnavailableView("Select something on the left", systemImage: "slider.horizontal.3")
    }

    /// The active modifiers' effect on the profile that is driving the fans.
    private func activeOverlay(for p: Profile) -> CurveOverlay? {
        guard p.id == model.status?.profileID else { return nil }
        let mods = model.modifiersInEffect()
        let effect = ModifierEffect.combine(mods)
        guard effect != ModifierEffect() else { return nil }
        return CurveOverlay(effect: effect, label: "with " + mods.map(\.name).joined(separator: " + "))
    }

    private func isBuiltIn(_ id: String) -> Bool { BuiltIn.profiles.contains { $0.id == id } }

    private func save(_ change: @escaping (inout ThermalConfig) -> Void) {
        Task {
            do { try await model.updateConfig(change) } catch { errorState.wrappedValue = error.localizedDescription }
        }
    }

    private func duplicate(_ id: String?) {
        guard let id, let p = model.config?.profile(id) else { return }
        var copy = p
        copy.id = "custom-" + UUID().uuidString.prefix(8).lowercased()
        copy.name = uniqueName(p.name + " copy")
        save { $0.profiles.append(copy) }
        selectionState.wrappedValue = "p:" + copy.id
    }

    /// Why a profile can't be deleted (nil = it can).
    private func deleteBlocker(_ id: String) -> String? {
        if isBuiltIn(id) { return "Built-in profiles can't be deleted." }
        if id == model.status?.profileID { return "It is in use; switch to another profile first." }
        if id == model.config?.activeProfile { return "It is your base profile; pick another one first." }
        if let r = model.config?.effectiveRules.first(where: { if case .profile(let p) = $0.action { return p == id } else { return false } }) {
            return "Rule “\(r.name)” switches to it; change or delete that rule first."
        }
        return nil
    }

    private func delete(_ id: String?) {
        guard let id else { return }
        if let reason = deleteBlocker(id) { model.report(message: reason); return }
        save { $0.profiles.removeAll { $0.id == id } }
        selectionState.wrappedValue = nil
    }

    private func uniqueName(_ base: String) -> String {
        let names = Set(model.config?.profiles.map(\.name) ?? [])
        if !names.contains(base) { return base }
        var n = 2
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    private func exportProfile(_ id: String?) {
        guard let id, let p = model.config?.profile(id), let data = try? ThermalJSON.encoder().encode(p) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = p.name + ".thermal-profile.json"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url) } catch { errorState.wrappedValue = error.localizedDescription }
    }

    private func importProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            var p = try ThermalJSON.decoder().decode(Profile.self, from: Data(contentsOf: url))
            p.id = "custom-" + UUID().uuidString.prefix(8).lowercased() // never overwrite an existing one
            p.name = uniqueName(p.name)
            save { $0.profiles.append(p) }
            selectionState.wrappedValue = "p:" + p.id
        } catch {
            errorState.wrappedValue = "Not a Thermal profile: \(error.localizedDescription)"
        }
    }
}

// MARK: - Editor

struct ProfileEditor: View {
    @Environment(AppModel.self) private var model
    let stored: Profile
    @Binding var error: String?
    private let draftState: State<Profile>
    private let savingState = State(wrappedValue: false)

    init(stored: Profile, error: Binding<String?>) {
        self.stored = stored
        _error = error
        draftState = State(wrappedValue: stored)
    }

    private var draft: Profile { draftState.wrappedValue }
    private var draftBinding: Binding<Profile> { draftState.projectedValue }
    private var fanCount: Int { max(model.status?.fans.count ?? 2, 1) }
    private var builtIn: Profile? { BuiltIn.profiles.first { $0.id == stored.id } }

    var body: some View {
        content.tracksUnsavedEdit(key: "p:" + stored.id, name: draft.name, dirty: draft != stored)
    }

    @ViewBuilder private var content: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    linkToggle
                    if draft.fans.count <= 1 {
                        FanModeEditor(title: "All fans", mode: modeBinding(0), fanIndex: 0, isActive: isActive)
                    } else {
                        ForEach(0..<fanCount, id: \.self) { i in
                            FanModeEditor(title: fanName(i), mode: modeBinding(i),
                                          fanIndex: i, isActive: isActive)
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            footer
        }
    }

    private var isActive: Bool { stored.id == model.status?.profileID }

    private var header: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(Self.symbols, id: \.self) { s in
                    Button { draftBinding.wrappedValue.symbol = s } label: { Label(s, systemImage: s) }
                }
            } label: { Image(systemName: draft.symbol).font(.title2) }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Icon")
            TextField("Name", text: draftBinding.name)
                .textFieldStyle(.plain).font(.title2.bold())
            Spacer()
            if isActive {
                Label("Active", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
            } else {
                Button("Use this profile") { model.setProfile(stored.id) }
                    .disabled(draft != stored)
                    .help(draft != stored ? "Save your changes first" : "")
            }
        }
    }

    private var linkToggle: some View {
        Toggle("Same setting for both fans", isOn: Binding(
            get: { draft.fans.count <= 1 },
            set: { linked in
                var p = draft
                if linked { p.fans = [p.mode(forFan: 0)] }
                else { p.fans = (0..<fanCount).map { p.mode(forFan: $0) } }
                draftBinding.wrappedValue = p
            }))
            .help("Both fans cool the same chip; separate settings are mostly useful for noise (e.g. a quieter fan on one side).")
    }

    private var footer: some View {
        HStack {
            if let builtIn, draft != builtIn {
                Button("Reset to default") { draftBinding.wrappedValue = builtIn }
            }
            Spacer()
            if draft != stored {
                Text(isActive ? "Changes apply to the fans when saved." : "Unsaved changes").font(.caption).foregroundStyle(.secondary)
                Button("Revert") { draftBinding.wrappedValue = stored }
            }
            Button("Save") { save() }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(draft == stored || savingState.wrappedValue || draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(12)
    }

    private func save() {
        let p = draft
        savingState.wrappedValue = true
        Task {
            do {
                try await model.updateConfig { c in
                    if let i = c.profiles.firstIndex(where: { $0.id == p.id }) { c.profiles[i] = p }
                }
            } catch {
                self.error = error.localizedDescription
            }
            savingState.wrappedValue = false
        }
    }

    private func modeBinding(_ i: Int) -> Binding<FanMode> {
        Binding(
            get: { draft.mode(forFan: i) },
            set: { m in
                var p = draft
                if p.fans.count <= 1 { p.fans = [m] } else {
                    while p.fans.count < fanCount { p.fans.append(p.fans.last ?? .system) }
                    p.fans[i] = m
                }
                draftBinding.wrappedValue = p
            })
    }

    private func fanName(_ i: Int) -> String {
        (model.status?.fans.first { $0.index == i }?.name ?? "Fan \(i + 1)") + " fan"
    }

    static let symbols = ["circle.lefthalf.filled", "moon.fill", "bolt.fill", "wind", "leaf.fill", "flame.fill",
                          "hammer.fill", "gamecontroller.fill", "film", "headphones", "person.wave.2.fill",
                          "desktopcomputer", "laptopcomputer", "snowflake", "tortoise.fill", "hare.fill", "star.fill"]
}

// MARK: - One fan's mode

struct FanModeEditor: View {
    @Environment(AppModel.self) private var model
    let title: String
    @Binding var mode: FanMode
    let fanIndex: Int
    let isActive: Bool

    private enum Kind: String, CaseIterable, Identifiable {
        case system = "macOS", fixed = "Fixed speed", curve = "Curve"
        var id: String { rawValue }
    }

    private var kind: Binding<Kind> {
        Binding(
            get: {
                switch mode {
                case .system: .system
                case .fixed: .fixed
                case .curve: .curve
                }
            },
            set: { k in
                switch k {
                case .system: mode = .system
                case .fixed: mode = .fixed(percent: 50)
                case .curve: mode = .curve(BuiltIn.balancedCurve)
                }
            })
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Mode", selection: kind) {
                    ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                switch mode {
                case .system:
                    Text("macOS controls this fan: usually off at idle and ramping up late, only once the Mac is quite warm.")
                        .font(.callout).foregroundStyle(.secondary)
                case .fixed(let p):
                    HStack {
                        Slider(value: Binding(get: { p }, set: { mode = .fixed(percent: $0.rounded()) }), in: 0...100, step: 5)
                        Text("\(Int(p)) %").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                    if let r = model.fanRanges[fanIndex] {
                        Text("≈ \(Int(rpm(forPercent: p, min: r.lowerBound, max: r.upperBound))) rpm")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .curve(let c):
                    CurveEditor(curve: Binding(get: { c }, set: { mode = .curve($0) }), fanIndex: fanIndex, isActive: isActive)
                }
            }
            .padding(6)
        } label: {
            Text(title).font(.headline)
        }
    }
}

// MARK: - Curve

/// What the curve chart overlays: the effective curve under these modifiers.
struct CurveOverlay: Equatable {
    var effect: ModifierEffect
    /// E.g. "with Build, Heavy work" or "if Build were on".
    var label: String
}

private struct CurveOverlayKey: EnvironmentKey {
    static let defaultValue: CurveOverlay? = nil
}

extension EnvironmentValues {
    var curveOverlay: CurveOverlay? {
        get { self[CurveOverlayKey.self] }
        set { self[CurveOverlayKey.self] = newValue }
    }
}

struct CurveEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.curveOverlay) private var overlay
    static let overlayTemps: [Double] = Array(stride(from: 30.0, through: 105, by: 1))
    @Binding var curve: Curve
    let fanIndex: Int
    let isActive: Bool
    private let draggingState = State<Int?>(wrappedValue: nil)
    private let advancedState = State(wrappedValue: false)
    private let sourcePickerState = State(wrappedValue: false)

    static let tempRange: ClosedRange<Double> = 30...105

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            chart.frame(height: 260)
            if let overlay {
                HStack(spacing: 6) {
                    Rectangle().fill(Color.orange).frame(width: 18, height: 2)
                    Text("Effective curve \(overlay.label)").font(.caption).foregroundStyle(.orange)
                    Text(OverlayText.describe(overlay.effect, delta: { model.tempDelta($0) })).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Drag points to change the curve. Click empty space to add a point; right-click a point to remove it.")
                .font(.caption).foregroundStyle(.secondary)

            pointTable

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Below \(model.temp(curve.startCelsius))")
                    Picker("", selection: $curve.below) {
                        Text("Hand back to macOS (fans can stop)").tag(IdleBehavior.system)
                        Text("Keep at minimum speed").tag(IdleBehavior.minimum)
                    }
                    .labelsHidden().fixedSize()
                }
                GridRow {
                    Text("Follows")
                    Picker("", selection: $curve.source) {
                        Text("CPU & GPU, category average (recommended)").tag(SensorSource.typical)
                        Text("CPU & GPU, hottest single sensor").tag(SensorSource.hotspot)
                        Text("CPU only, category average").tag(SensorSource(["group:cpu"], aggregate: .typical))
                        Text("GPU only, category average").tag(SensorSource(["group:gpu"], aggregate: .typical))
                        if !Self.knownSources.contains(curve.source) {
                            Text(SensorSourcePicker.describe(curve.source, sensors: model.detail?.sensors ?? [])).tag(curve.source)
                        }
                    }
                    .labelsHidden().fixedSize()
                    Button("Other sensor…") { sourcePickerState.wrappedValue = true }
                        .popover(isPresented: sourcePickerState.projectedValue) {
                            SensorSourcePicker { picked in
                                curve.source = picked
                                sourcePickerState.wrappedValue = false
                            }
                        }
                }
            }

            DisclosureGroup("Advanced response", isExpanded: advancedState.projectedValue) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    numberRow("Smoothing", value: $curve.smoothingSeconds, range: 0...30, step: 1, unit: "s",
                              help: "Averages the input over this time; higher ignores short spikes.")
                    numberRow("Hysteresis", value: $curve.hysteresis, range: 0...10, step: 0.5, unit: model.tempUnit,
                              display: { model.tempDelta($0, decimals: 1) },
                              help: "Temperature must drop this much before the fans slow down; stops hunting.")
                    numberRow("Ramp up", value: $curve.rampUpPercentPerSecond, range: 1...100, step: 1, unit: "%/s",
                              help: "How fast fans may speed up.")
                    numberRow("Ramp down", value: $curve.rampDownPercentPerSecond, range: 0.5...50, step: 0.5, unit: "%/s",
                              help: "How fast fans may slow down; low values sound calmer.")
                }
                .padding(.top, 6)
            }
        }
    }

    static let knownSources: [SensorSource] = [.typical, .hotspot,
                                               SensorSource(["group:cpu"], aggregate: .typical),
                                               SensorSource(["group:gpu"], aggregate: .typical)]

    // MARK: Chart

    private var sortedPoints: [(index: Int, point: CurvePoint)] {
        curve.points.enumerated().map { ($0.offset, $0.element) }.sorted { $0.point.celsius < $1.point.celsius }
    }

    private func display(_ c: Double) -> Double { model.displayTemp(c) }
    private func celsius(fromDisplay v: Double) -> Double { model.useFahrenheit ? (v - 32) * 5 / 9 : v }

    private var chart: some View {
        let pts = sortedPoints
        let lo = display(Self.tempRange.lowerBound), hi = display(Self.tempRange.upperBound)
        return Chart {
            if let first = pts.first {
                // Region handed to macOS / held at minimum below the first point.
                RectangleMark(xStart: .value("t", lo), xEnd: .value("t", display(first.point.celsius)),
                              yStart: .value("%", 0), yEnd: .value("%", 100))
                    .foregroundStyle(Color.secondary.opacity(0.08))
                    .annotation(position: .overlay, alignment: .center) {
                        Text(curve.below == .system ? "macOS" : "minimum").font(.caption2).foregroundStyle(.tertiary)
                    }
            }
            ForEach(pts, id: \.index) { item in
                LineMark(x: .value("Temperature", display(item.point.celsius)), y: .value("Fan", item.point.percent),
                         series: .value("Line", "profile"))
                    .interpolationMethod(.linear)
            }
            if let last = pts.last {
                LineMark(x: .value("Temperature", display(last.point.celsius)), y: .value("Fan", last.point.percent),
                         series: .value("Line", "tail"))
                LineMark(x: .value("Temperature", hi), y: .value("Fan", last.point.percent),
                         series: .value("Line", "tail"))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            if let overlay {
                // Effective curve: the profile as the modifiers reshape it (same math as the
                // controller), with the difference shaded.
                ForEach(Self.overlayTemps, id: \.self) { t in
                    let base = t < curve.startCelsius ? 0 : curve.percent(at: t)
                    let eff = overlay.effect.effectivePercent(curve, at: t) ?? 0
                    AreaMark(x: .value("Temperature", display(t)), yStart: .value("Fan", base), yEnd: .value("Fan", eff),
                             series: .value("Line", "delta"))
                        .foregroundStyle(Color.orange.opacity(0.15))
                    LineMark(x: .value("Temperature", display(t)), y: .value("Fan", eff), series: .value("Line", "effective"))
                        .foregroundStyle(Color.orange)
                        .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 3]))
                }
            }
            ForEach(pts, id: \.index) { item in
                PointMark(x: .value("Temperature", display(item.point.celsius)), y: .value("Fan", item.point.percent))
                    .symbolSize(draggingState.wrappedValue == item.index ? 160 : 90)
                    .annotation(position: .top, spacing: 4) {
                        if draggingState.wrappedValue == item.index {
                            Text("\(model.temp(item.point.celsius)) → \(Int(item.point.percent)) %")
                                .font(.caption2.monospacedDigit()).padding(3)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
            }
        }
        .chartXScale(domain: lo...hi)
        .chartYScale(domain: 0...100)
        .chartXAxisLabel(model.tempUnit)
        .chartYAxisLabel("fan % of range")
        .accessibilityLabel("Fan curve")
        .accessibilityValue(pts.map { "\(model.temp($0.point.celsius)) to \(Int($0.point.percent)) %" }.joined(separator: ", ")
            + ". Edit the points in the Points list below.")
        .chartOverlay { proxy in
            GeometryReader { geo in
                // Live marker in its own view: only it redraws on each status update.
                LiveCurveMarker(proxy: proxy, plotFrame: proxy.plotFrame.map { geo[$0] } ?? .zero,
                                useHotspot: curve.source == .hotspot, fanIndex: fanIndex, isActive: isActive,
                                range: Self.tempRange, display: display)
                    .allowsHitTesting(false)
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .gesture(dragGesture(proxy: proxy, geo: geo))
                    .onTapGesture { location in addPoint(at: location, proxy: proxy, geo: geo) }
                    .contextMenu {
                        ForEach(sortedPoints, id: \.index) { item in
                            Button("Remove point \(model.temp(item.point.celsius)) → \(Int(item.point.percent)) %") {
                                removePoint(item.index)
                            }
                            .disabled(curve.points.count <= 2)
                        }
                    }
            }
        }
    }

    private func value(at location: CGPoint, proxy: ChartProxy, geo: GeometryProxy) -> (celsius: Double, percent: Double)? {
        guard let frame = proxy.plotFrame.map({ geo[$0] }) else { return nil }
        let p = CGPoint(x: location.x - frame.minX, y: location.y - frame.minY)
        guard let (t, pct): (Double, Double) = proxy.value(at: p) else { return nil }
        return (celsius(fromDisplay: t), pct)
    }

    private func nearestPoint(to location: CGPoint, proxy: ChartProxy, geo: GeometryProxy) -> Int? {
        guard let frame = proxy.plotFrame.map({ geo[$0] }) else { return nil }
        var best: (Int, CGFloat)?
        for (i, pt) in curve.points.enumerated() {
            guard let x = proxy.position(forX: display(pt.celsius)), let y = proxy.position(forY: pt.percent) else { continue }
            let d = hypot(x + frame.minX - location.x, y + frame.minY - location.y)
            if d < 16, d < (best?.1 ?? .infinity) { best = (i, d) }
        }
        return best?.0
    }

    private func dragGesture(proxy: ChartProxy, geo: GeometryProxy) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { g in
                if draggingState.wrappedValue == nil {
                    draggingState.wrappedValue = nearestPoint(to: g.startLocation, proxy: proxy, geo: geo)
                }
                guard let i = draggingState.wrappedValue, let v = value(at: g.location, proxy: proxy, geo: geo) else { return }
                movePoint(i, celsius: v.celsius, percent: v.percent)
            }
            .onEnded { _ in draggingState.wrappedValue = nil }
    }

    /// Moves a point, keeping it between its neighbours (≥ 1 °C apart) and within range.
    private func movePoint(_ i: Int, celsius c: Double, percent p: Double) {
        var pts = curve.points
        let others = pts.enumerated().filter { $0.offset != i }.map(\.element.celsius)
        let current = pts[i].celsius
        let lower = (others.filter { $0 < current }.max() ?? Self.tempRange.lowerBound - 1) + 1
        let upper = (others.filter { $0 > current }.min() ?? Self.tempRange.upperBound + 1) - 1
        pts[i].celsius = min(max(c.rounded(), lower), upper)
        pts[i].percent = min(max(p.rounded(), 0), 100)
        curve.points = pts
    }

    private func addPoint(at location: CGPoint, proxy: ChartProxy, geo: GeometryProxy) {
        guard nearestPoint(to: location, proxy: proxy, geo: geo) == nil,
              let v = value(at: location, proxy: proxy, geo: geo) else { return }
        let c = v.celsius.rounded()
        guard Self.tempRange.contains(c), !curve.points.contains(where: { abs($0.celsius - c) < 1 }) else { return }
        curve.points.append(CurvePoint(c, min(max(v.percent.rounded(), 0), 100)))
        curve.points.sort { $0.celsius < $1.celsius }
    }

    private func removePoint(_ i: Int) {
        guard curve.points.count > 2 else { return }
        curve.points.remove(at: i)
    }

    // MARK: Precise editing

    private var pointTable: some View {
        DisclosureGroup("Points") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(sortedPoints.enumerated()), id: \.element.index) { n, item in
                    HStack {
                        Stepper(value: Binding(get: { item.point.celsius },
                                               set: { movePoint(item.index, celsius: $0, percent: item.point.percent) }),
                                in: Self.tempRange, step: 1) {
                            Text(model.temp(item.point.celsius)).monospacedDigit().frame(width: 60, alignment: .trailing)
                        }
                        .accessibilityLabel("Point \(n + 1) temperature")
                        .accessibilityValue(model.temp(item.point.celsius))
                        Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                        Stepper(value: Binding(get: { item.point.percent },
                                               set: { movePoint(item.index, celsius: item.point.celsius, percent: $0) }),
                                in: 0...100, step: 5) {
                            Text("\(Int(item.point.percent)) %").monospacedDigit().frame(width: 48, alignment: .trailing)
                        }
                        .accessibilityLabel("Point \(n + 1) fan speed")
                        .accessibilityValue("\(Int(item.point.percent)) %")
                        if let r = model.fanRanges[fanIndex] {
                            Text("≈ \(Int(rpm(forPercent: item.point.percent, min: r.lowerBound, max: r.upperBound))) rpm")
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Spacer()
                        Button { removePoint(item.index) } label: { Image(systemName: "minus.circle") }
                            .accessibilityLabel("Remove point \(n + 1)")
                            .buttonStyle(.borderless).disabled(curve.points.count <= 2)
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    private func numberRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double,
                           unit: String, display: ((Double) -> String)? = nil, help: String) -> some View {
        GridRow {
            Text(title)
            Stepper(value: value, in: range, step: step) {
                Text(display?(value.wrappedValue) ?? "\(value.wrappedValue.formatted(.number.precision(.fractionLength(0...1)))) \(unit)")
                    .monospacedDigit().frame(width: 64, alignment: .trailing)
            }
            Text(help).font(.caption).foregroundStyle(.secondary)
        }
    }
}

enum OverlayText {
    /// "shifted 8 °C earlier · at least 25 % · capped at 30 %".
    static func describe(_ e: ModifierEffect, delta: (Double) -> String) -> String {
        var parts: [String] = []
        if e.curveOffset > 0 { parts.append("shifted \(delta(e.curveOffset)) earlier") }
        if e.addPercent > 0 { parts.append("raised \(Int(e.addPercent)) %") }
        if e.minPercent > 0 { parts.append("at least \(Int(e.minPercent)) %") }
        if let cap = e.maxPercent { parts.append("capped at \(Int(cap)) %") }
        return parts.joined(separator: " · ")
    }
}

/// The "now" line and the fan's actual speed dot on a curve chart. Reads the live status itself,
/// so a status update redraws this small view and not the chart.
struct LiveCurveMarker: View {
    @Environment(AppModel.self) private var model
    let proxy: ChartProxy
    let plotFrame: CGRect
    let useHotspot: Bool
    let fanIndex: Int
    let isActive: Bool
    let range: ClosedRange<Double>
    let display: (Double) -> Double

    var body: some View {
        if let st = model.status, plotFrame.width > 0,
           let t = useHotspot ? st.hotspot : (st.typical ?? st.hotspot) {
            if let x = proxy.position(forX: display(min(max(t, range.lowerBound), range.upperBound))) {
                let px = plotFrame.minX + x
                ZStack(alignment: .topLeading) {
                    Path { p in
                        p.move(to: CGPoint(x: px, y: plotFrame.minY))
                        p.addLine(to: CGPoint(x: px, y: plotFrame.maxY))
                    }
                    .stroke(Color.orange.opacity(0.6), lineWidth: 1)
                    Text("now \(model.temp(t))").font(.caption2).foregroundStyle(.orange)
                        .position(x: px + 28, y: plotFrame.minY + 6)
                    if isActive, let f = st.fans.first(where: { $0.index == fanIndex }), f.control == "manual", f.maxRPM > f.minRPM,
                       let y = proxy.position(forY: max(0, min(100, (f.actualRPM - f.minRPM) / (f.maxRPM - f.minRPM) * 100))) {
                        Circle().fill(Color.orange).frame(width: 11, height: 11)
                            .position(x: px, y: plotFrame.minY + y)
                    }
                }
            }
        }
    }
}

/// Any sensor group (average with hot-spot floor) or single sensor as a curve input, like
/// Macs Fan Control's "sensor-based" mode. Lists live values so you can see what you pick.
struct SensorSourcePicker: View {
    @Environment(AppModel.self) private var model
    let pick: (SensorSource) -> Void
    private let query = State(wrappedValue: "")

    static func describe(_ s: SensorSource, sensors: [SensorReading]) -> String {
        let names = s.inputs.map { input -> String in
            if input.hasPrefix("group:") { return SensorCatalog.groupNames[String(input.dropFirst(6))] ?? input }
            return sensors.first { $0.id == input }?.name ?? input
        }
        let how = s.aggregate == .typical ? "average" : s.aggregate == .max ? "hottest" : s.aggregate.rawValue
        return "\(names.joined(separator: " + ")) (\(how))"
    }

    var body: some View {
        let sensors = (model.detail?.sensors ?? []).filter { searchMatches(query.wrappedValue, [$0.name, $0.id, $0.group]) }
        let groups = ["cpu", "cpu.p", "cpu.e", "gpu", "soc", "memory", "storage", "battery"]
            .filter { g in searchMatches(query.wrappedValue, [g, SensorCatalog.groupNames[g] ?? g]) }
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search sensors", text: query.projectedValue).textFieldStyle(.roundedBorder)
            List {
                Section("Groups (average, with a hot-spot floor)") {
                    ForEach(groups, id: \.self) { g in
                        Button {
                            pick(SensorSource(["group:" + g], aggregate: .typical))
                        } label: {
                            HStack {
                                Text(SensorCatalog.groupNames[g] ?? g)
                                Spacer()
                                if let v = model.detail?.groups[g]?.mean { Text(model.temp(v)).monospacedDigit().foregroundStyle(.secondary) }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section("Single sensor") {
                    if model.detail == nil { Text("Loading…").foregroundStyle(.secondary) }
                    ForEach(sensors, id: \.id) { r in
                        Button {
                            pick(SensorSource([r.id], aggregate: .max))
                        } label: {
                            HStack {
                                Text(r.name)
                                Text(SensorCatalog.groupNames[r.group] ?? r.group).font(.caption).foregroundStyle(.tertiary)
                                Spacer()
                                Text(model.temp(r.celsius)).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(width: 380, height: 380)
            Text("A single sensor reacts to every spike; raise Smoothing under Advanced if the fans hunt.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .task { await model.loadDetailOnce() }
    }
}
