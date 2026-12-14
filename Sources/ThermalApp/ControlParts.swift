import AppKit
import Charts
import SwiftUI
import ThermalCore

// MARK: - Search

/// Universal search: every word of the query must appear in one of the fields.
func searchMatches(_ query: String, _ fields: [String]) -> Bool {
    let words = query.lowercased().split(separator: " ").map(String.init)
    guard !words.isEmpty else { return true }
    let text = fields.joined(separator: " ").lowercased()
    return words.allSatisfy { text.contains($0) }
}

/// Searchable text of the automation items (shared with the sidebar's match counts).
enum AutomationSearch {
    static func fields(_ m: Modifier) -> [String] {
        [m.id, m.name, "modifier", ModifierText.effects(m), ModifierText.cooldown(m, temp: { "\(Int($0))" })]
    }

    static func fields(_ w: WorkloadRule, modifierName: String) -> [String] {
        [w.id, w.name, "detection workload", modifierName] + w.processes
    }

    static func fields(_ r: AutomationRule, profileName: (String) -> String, modifierName: (String) -> String) -> [String] {
        [r.id, r.name, "rule", RuleText.action(r.action, profileName: profileName, modifierName: modifierName)]
            + r.conditions.map(\.description)
    }

    static func count(_ q: String, config: ThermalConfig?) -> Int {
        guard let c = config else { return 0 }
        let modName = { (id: String) in c.modifier(id)?.name ?? id }
        let profName = { (id: String) in c.profile(id)?.name ?? id }
        return c.modifiers.filter { searchMatches(q, fields($0)) }.count
            + c.effectiveWorkloads.filter { searchMatches(q, fields($0, modifierName: modName($0.modifier))) }.count
            + c.effectiveRules.filter { searchMatches(q, fields($0, profileName: profName, modifierName: modName)) }.count
    }
}

enum ModifierText {
    static func effects(_ m: Modifier) -> String {
        var parts: [String] = []
        if m.minPercent > 0 { parts.append("at least \(Int(m.minPercent)) %") }
        if m.addPercent > 0 { parts.append("+\(Int(m.addPercent)) %") }
        if m.curveOffset > 0 { parts.append("ramps \(Int(m.curveOffset)) °C earlier") }
        if let cap = m.maxPercent { parts.append("at most \(Int(cap)) %") }
        return parts.joined(separator: " · ")
    }

    static func cooldown(_ m: Modifier, temp: (Double) -> String) -> String {
        if !m.raisesSpeed { return "Ends the moment it switches off" }
        let c = m.cooldown
        if c.maxSeconds == 0 { return "Ends as soon as it is switched off" }
        var s = "Afterwards: at least \(Int(c.minSeconds)) s"
        if let target = c.untilBelowCelsius { s += ", then until below \(temp(target))" }
        return s + ", at most \(formatDuration(c.maxSeconds))"
    }
}

enum RuleText {
    static func conditions(_ r: AutomationRule) -> String {
        r.conditions.map(\.description).joined(separator: " and ")
    }

    static func action(_ a: RuleAction, profileName: (String) -> String, modifierName: (String) -> String) -> String {
        switch a {
        case .profile(let id): return "use profile \(profileName(id))"
        case .modifier(let id): return "switch on \(modifierName(id))"
        }
    }
}

// MARK: - Now driving the fans

/// Top of the Control page: the profile plus every modifier currently on, as chips. Clicking
/// one selects it.
struct NowDrivingStrip: View {
    @Environment(AppModel.self) private var model
    let select: (String) -> Void

    var body: some View {
        if let st = model.status {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Text("Now:").font(.callout).foregroundStyle(.secondary)
                    Chip(title: st.profileName, detail: origin(st),
                         symbol: model.config?.profile(st.profileID)?.symbol ?? "circle", prominent: true) {
                        select("p:" + st.profileID)
                    }
                    ForEach(st.modifiers, id: \.id) { m in
                        Image(systemName: "plus").font(.caption).foregroundStyle(.tertiary)
                        Chip(title: m.name, detail: ModifierState.short(m, model: model),
                             symbol: "square.stack.3d.up", prominent: false) {
                            select("m:" + m.id)
                        }
                    }
                    if !st.overrides.isEmpty {
                        Image(systemName: "plus").font(.caption).foregroundStyle(.tertiary)
                        Chip(title: "Manual fan pin", detail: "from the menu", symbol: "pin.fill", prominent: false) {}
                    }
                    if st.emergency {
                        Chip(title: "EMERGENCY", detail: "all fans max", symbol: "exclamationmark.triangle.fill", prominent: true) {}
                            .foregroundStyle(.red)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
        }
    }

    private func origin(_ st: ThermalStatus) -> String {
        if let rule = st.profileRule { return "rule: \(rule)" }
        if st.profilePinned == true { return "picked by you · overrides rules" }
        return "picked by you"
    }
}

struct Chip: View {
    let title: String
    let detail: String
    let symbol: String
    let prominent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.callout.weight(prominent ? .semibold : .regular))
                    Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8).fill(prominent ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - List pieces

struct SectionHeader: View {
    let title: String
    let detail: String
    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(detail).font(.caption2).foregroundStyle(.tertiary)
        }
    }
}

struct ListRow: View {
    let title: String
    let symbol: String
    let dim: Bool
    let status: String?
    let note: String?

    var body: some View {
        HStack(spacing: 6) {
            Label(title, systemImage: symbol).foregroundStyle(dim ? .secondary : .primary).lineLimit(1)
            Spacer()
            if let note { Text(note).font(.caption2).foregroundStyle(.tertiary) }
            if let status { StatusBadge(text: status) }
        }
    }
}

// MARK: - Details

/// A modifier: what it does (editable), when it ends, and a preview of what it does to the
/// curve that is driving the fans now.
struct ModifierDetail: View {
    @Environment(AppModel.self) private var model
    @Binding var error: String?
    let stored: Modifier
    let select: (String) -> Void
    private let draftState: State<Modifier>

    init(modifier: Modifier, error: Binding<String?>, select: @escaping (String) -> Void) {
        stored = modifier
        self.select = select
        _error = error
        draftState = State(wrappedValue: modifier)
    }

    private var draft: Modifier { draftState.wrappedValue }
    private var d: Binding<Modifier> { draftState.projectedValue }

    var body: some View {
        content.tracksUnsavedEdit(key: "m:" + stored.id, name: draft.name, dirty: draft != stored)
    }

    @ViewBuilder private var content: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(draft.name).font(.title2.bold())
                    ModifierTriggers(modifier: stored, select: select)
                    GroupBox {
                        preview.padding(4)
                    } label: { Label("Effect on the curve", systemImage: "chart.xyaxis.line") }
                    Text("Modifiers stack on whatever profile is active: ramp-earlier offsets and raises add up (max 20 °C / 50 %), the highest minimum and the lowest cap win. Safety always overrides. The preview updates as you edit, before saving.")
                        .font(.caption).foregroundStyle(.secondary)

                    GroupBox("Effect") {
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                            stepRow("Ramp earlier by", d.curveOffset, 0...20, 1, "°C", "The curve acts as if it were this much warmer.")
                            stepRow("Raise by", d.addPercent, 0...50, 5, "%", "Added to the curve's output.")
                            stepRow("At least", d.minPercent, 0...100, 5, "%", "Floor; also takes the fans from macOS while on.")
                            GridRow {
                                Toggle("Cap at", isOn: Binding(get: { draft.maxPercent != nil },
                                                               set: { d.wrappedValue.maxPercent = $0 ? 30 : nil }))
                                if draft.maxPercent != nil {
                                    Stepper(value: Binding(get: { draft.maxPercent ?? 30 }, set: { d.wrappedValue.maxPercent = $0 }),
                                            in: 0...100, step: 5) { Text("\(Int(draft.maxPercent ?? 30)) %").monospacedDigit() }
                                } else { Text("no cap").foregroundStyle(.secondary) }
                                Text("Ceiling, e.g. quiet during calls (safety still overrides).").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(4)
                    }
                    GroupBox("After it is switched off") {
                        if !draft.raisesSpeed {
                            Text("Ends immediately: a cap or limit is lifted the moment the modifier switches off. A cooldown only applies to modifiers that raise the fans.")
                                .font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
                        } else {
                        if draft.maxPercent != nil {
                            Text("The cap is lifted immediately; the cooldown below only keeps the raising part, so the Mac can cool down.")
                                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
                        }
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                            stepRow("Hold at least", d.cooldown.minSeconds, 0...600, 5, "s", "Always held this long.")
                            GridRow {
                                Toggle("Until below", isOn: Binding(get: { draft.cooldown.untilBelowCelsius != nil },
                                                                     set: { d.wrappedValue.cooldown.untilBelowCelsius = $0 ? 60 : nil }))
                                if let t = draft.cooldown.untilBelowCelsius {
                                    Stepper(value: Binding(get: { t }, set: { d.wrappedValue.cooldown.untilBelowCelsius = $0 }),
                                            in: 35...95, step: 1) { Text(model.temp(t)).monospacedDigit() }
                                } else { Text("—").foregroundStyle(.secondary) }
                                Text("Ends early once the CPU/GPU average is this cool.").font(.caption).foregroundStyle(.secondary)
                            }
                            stepRow("At most", d.cooldown.maxSeconds, 0...1800, 15, "s", "Ends by then at the latest (0: ends immediately).")
                        }
                        .padding(4)
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                if let builtIn = BuiltIn.modifiers.first(where: { $0.id == stored.id }), draft != builtIn {
                    Button("Reset to default") { d.wrappedValue = builtIn }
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

    private var preview: some View { ModifierEffectPreview(modifier: draft) }

    private func stepRow(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double,
                         _ unit: String, _ help: String) -> some View {
        GridRow {
            Text(title)
            Stepper(value: value, in: range, step: step) {
                Text("\(Int(value.wrappedValue)) \(unit)").monospacedDigit().frame(width: 56, alignment: .trailing)
            }
            Text(help).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func save() {
        let m = draft
        Task {
            do {
                try await model.updateConfig { c in
                    if let i = c.modifiers.firstIndex(where: { $0.id == m.id }) { c.modifiers[i] = m }
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// What a modifier does to the curve of the active profile: on its own, and stacked with the
/// other modifiers that are on now (or would be together, if this one is off).
struct ModifierEffectPreview: View {
    @Environment(AppModel.self) private var model
    let modifier: Modifier

    var body: some View {
        let alone = ModifierEffect.combine([modifier])
        let others = model.modifiersInEffect(excluding: modifier.id)
        let stack = others.isEmpty ? nil : ModifierEffect.combine(others + [modifier])
        if let st = model.status, let p = model.config?.profile(st.profileID) {
            VStack(alignment: .leading, spacing: 6) {
                if case .curve(let c) = p.mode(forFan: 0) {
                    EffectPreviewChart(curve: c, effect: alone, stack: stack).frame(height: 210)
                } else {
                    Text("\(p.name) has no curve, so only the floor and cap apply.").font(.callout).foregroundStyle(.secondary)
                }
                legendRow(color: .accentColor, dash: false, title: "\(p.name) (active profile)", detail: nil)
                legendRow(color: .orange, dash: true, title: "With \(modifier.name)",
                          detail: OverlayText.describe(alone).isEmpty ? "no change" : OverlayText.describe(alone))
                if let stack {
                    legendRow(color: .red, dash: true,
                              title: "Stacked: " + (others.map(\.name) + [modifier.name]).joined(separator: " + "),
                              detail: OverlayText.describe(stack) + stackNote(others + [modifier]))
                }
            }
        }
    }

    private func legendRow(color: Color, dash: Bool, title: String, detail: String?) -> some View {
        HStack(spacing: 6) {
            Path { p in p.move(to: CGPoint(x: 0, y: 1)); p.addLine(to: CGPoint(x: 18, y: 1)) }
                .stroke(color, style: StrokeStyle(lineWidth: 2, dash: dash ? [4, 2] : []))
                .frame(width: 18, height: 2)
            Text(title).font(.caption)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
    }

    /// Notes where the stacking limits kicked in.
    private func stackNote(_ mods: [Modifier]) -> String {
        var notes: [String] = []
        if mods.map(\.curveOffset).reduce(0, +) > ModifierEffect.maxTotalOffset { notes.append("offset limited to \(Int(ModifierEffect.maxTotalOffset)) °C") }
        if mods.map(\.addPercent).reduce(0, +) > ModifierEffect.maxTotalAdd { notes.append("raise limited to \(Int(ModifierEffect.maxTotalAdd)) %") }
        return notes.isEmpty ? "" : " (" + notes.joined(separator: ", ") + ")"
    }
}

/// Read-only curve with a modifier's effect, and optionally the full stack, overlaid (same math
/// as the controller).
struct EffectPreviewChart: View {
    @Environment(AppModel.self) private var model
    let curve: Curve
    let effect: ModifierEffect
    var stack: ModifierEffect?

    private func x(_ c: Double) -> Double { model.useFahrenheit ? c * 9 / 5 + 32 : c }

    var body: some View {
        Chart {
            ForEach(CurveEditor.overlayTemps, id: \.self) { t in
                let base = t < curve.startCelsius ? 0 : curve.percent(at: t)
                let eff = effect.effectivePercent(curve, at: t) ?? 0
                AreaMark(x: .value("t", x(t)), yStart: .value("%", base), yEnd: .value("%", eff), series: .value("s", "delta"))
                    .foregroundStyle(Color.orange.opacity(0.15))
                LineMark(x: .value("t", x(t)), y: .value("%", base), series: .value("s", "profile"))
                    .foregroundStyle(Color.accentColor)
                LineMark(x: .value("t", x(t)), y: .value("%", eff), series: .value("s", "modifier"))
                    .foregroundStyle(Color.orange)
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 3]))
                if let stack {
                    LineMark(x: .value("t", x(t)), y: .value("%", stack.effectivePercent(curve, at: t) ?? 0), series: .value("s", "stack"))
                        .foregroundStyle(Color.red)
                        .lineStyle(StrokeStyle(lineWidth: 2, dash: [2, 2]))
                }
            }
        }
        .chartXScale(domain: x(30)...x(105))
        .chartYScale(domain: 0...100)
        .chartXAxisLabel(model.useFahrenheit ? "°F" : "°C")
        .chartYAxisLabel("fan %")
    }
}

/// Everything that switches a modifier on: by hand, workload detection, rules.
struct ModifierTriggers: View {
    @Environment(AppModel.self) private var model
    let modifier: Modifier
    let select: (String) -> Void

    var body: some View {
        let c = model.config
        let workloads = (c?.effectiveWorkloads ?? []).filter { $0.modifier == modifier.id }
        let rules = (c?.effectiveRules ?? []).filter { if case .modifier(let id) = $0.action { return id == modifier.id } else { return false } }
        let live = Dictionary((model.status?.workloads ?? []).map { ($0.ruleID, $0) }, uniquingKeysWith: { a, _ in a })
        let matching = Set(model.status?.matchingRules ?? [])
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                ManualTrigger(modifier: modifier)
                if !workloads.isEmpty {
                    Divider()
                    Text("Automatic: when one of these workloads runs").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(workloads) { w in WorkloadRow(rule: w, live: live[w.id]) }
                }
                if !rules.isEmpty {
                    Divider()
                    Text("Automatic: rules").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(rules) { r in
                        HStack {
                            RuleRow(rule: r, matching: matching.contains(r.id), action: "switch on \(modifier.name)")
                            Button { select("r:" + r.id) } label: { Image(systemName: "chevron.right") }.buttonStyle(.borderless)
                        }
                    }
                }
                if workloads.isEmpty && rules.isEmpty {
                    Text("Only by hand: no detection or rule switches it on.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(4)
        } label: { Label("Switched on by", systemImage: "bolt") }
    }
}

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
    let set: (Int) -> Void

    var body: some View {
        Picker("", selection: Binding(get: { minute - minute % 15 }, set: set)) {
            ForEach(Array(stride(from: 0, to: 24 * 60, by: 15)), id: \.self) { m in
                Text(String(format: "%02d:%02d", m / 60, m % 60)).tag(m)
            }
        }
        .labelsHidden().fixedSize()
    }
}

// MARK: - Rows

struct GroupHeader: View {
    let title: String
    let symbol: String
    let summary: String
    let badge: String?

    var body: some View {
        HStack(spacing: 10) {
            Label(title, systemImage: symbol).font(.headline)
            Text(summary).font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let badge { StatusBadge(text: badge) }
        }
        .padding(.vertical, 3)
    }
}

struct StatusBadge: View {
    let text: String
    var body: some View {
        Text(text).font(.caption)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .background(Capsule().fill(Color.accentColor.opacity(0.2)))
    }
}

struct WorkloadRow: View {
    @Environment(AppModel.self) private var model
    let rule: WorkloadRule
    let live: WorkloadMatch?

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(rule.name).foregroundStyle(rule.enabled ? .primary : .secondary)
                    if live?.active == true { StatusBadge(text: "detected") }
                }
                Text(rule.isGeneric ? "Any app or terminal session" : rule.processes.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Text("≥ \(Int(rule.minCPUPercent)) % CPU for \(Int(rule.sustainSeconds)) s · ends \(Int(rule.releaseSeconds)) s after it stops")
                    .font(.caption).foregroundStyle(.tertiary)
                if let live {
                    Text("Now: \(live.summary)").font(.caption.monospacedDigit())
                        .foregroundStyle(live.active ? Color.accentColor : .secondary)
                }
            }
            Spacer()
            Toggle("", isOn: Binding(get: { rule.enabled }, set: { on in save(on) }))
                .toggleStyle(.switch).labelsHidden()
        }
        .padding(.vertical, 2)
    }

    private func save(_ on: Bool) {
        let id = rule.id
        Task {
            do { try await model.updateConfig { c in
                var rules = c.effectiveWorkloads
                if let i = rules.firstIndex(where: { $0.id == id }) { rules[i].enabled = on }
                c.workloads = rules
            } } catch { model.report(error) }
        }
    }
}

struct RuleRow: View {
    @Environment(AppModel.self) private var model
    let rule: AutomationRule
    let matching: Bool
    let action: String

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(rule.name).foregroundStyle(rule.enabled ? .primary : .secondary)
                    if matching { StatusBadge(text: "matching now") }
                }
                Text("When \(RuleText.conditions(rule)) → \(action)").font(.caption).foregroundStyle(.secondary)
                Text("Priority \(rule.priority)").font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            Toggle("", isOn: Binding(get: { rule.enabled }, set: { on in save(on) }))
                .toggleStyle(.switch).labelsHidden()
        }
        .padding(.vertical, 2)
    }

    private func save(_ on: Bool) {
        let id = rule.id
        Task {
            do { try await model.updateConfig { c in
                var rules = c.effectiveRules
                if let i = rules.firstIndex(where: { $0.id == id }) { rules[i].enabled = on }
                c.rules = rules
            } } catch { model.report(error) }
        }
    }
}

/// "By hand" line of a modifier: switch (or Boost button) plus what holds it on right now.
struct ManualTrigger: View {
    @Environment(AppModel.self) private var model
    let modifier: Modifier

    var body: some View {
        let entry = model.status?.modifiers.first { $0.id == modifier.id }
        HStack {
            Text("By hand")
            if model.isModifierAuto(modifier.id) {
                Text("(it is on automatically now; it stays on while its trigger lasts)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let entry {
                StatusBadge(text: model.phaseText(entry))
                if let why = entry.because { Text(why).font(.caption).foregroundStyle(Color.accentColor).lineLimit(1) }
            }
            Spacer()
            if modifier.id == BuiltIn.boost.id {
                Button(entry == nil ? "Boost 15 min" : "Stop") { model.boost(seconds: entry == nil ? 900 : nil) }
            } else {
                Toggle("", isOn: Binding(get: { model.isModifierOn(modifier.id) },
                                         set: { model.setModifier(modifier.id, on: $0) }))
                    .toggleStyle(.switch).labelsHidden()
            }
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// Wording for an active modifier's state, shared by the Control chips (short) and the
/// Overview card (badge + full detail).
enum ModifierState {
    /// "manual", "detected", "rule: In a call", joined.
    static func origin(_ m: ActiveModifier) -> String? {
        guard let t = m.triggers, !t.isEmpty else { return nil }
        return t.map { $0.hasPrefix("rule:") ? "rule: " + $0.dropFirst(5) : $0 }.joined(separator: " + ")
    }

    /// Badge: "Active (manual)", "Active (detected)", "Cooling down".
    static func badge(_ m: ActiveModifier) -> String {
        if m.phase == "cooling down" { return "Cooling down" }
        return origin(m).map { "Active (\($0))" } ?? "Active"
    }

    /// One short line for a chip: "detected", "manual · 12m left", "cooling · ≤ 1m 55s".
    static func short(_ m: ActiveModifier, model: AppModel) -> String {
        if m.phase == "cooling down" {
            if let r = m.remaining { return "cooling · ≤ \(formatDuration(r))" }
            return "cooling"
        }
        var s = origin(m) ?? "active"
        if let r = m.remaining { s += " · \(formatDuration(r)) left" }
        return s
    }
}

/// Overview card: every modifier on now, why, its phase and stats, and the combined effect.
struct ActiveModifiersCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let st = model.status {
            let mods = st.modifiers.compactMap { a in model.config?.modifier(a.id).map { (a, $0) } }
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    if mods.isEmpty {
                        Text("None: the fans follow \(st.profileName).").foregroundStyle(.secondary)
                    }
                    ForEach(mods, id: \.0.id) { active, m in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(m.name).font(.headline)
                                    StatusBadge(text: ModifierState.badge(active))
                                }
                                if let why = active.because, active.phase == "active" {
                                    Text(why).font(.caption.monospacedDigit()).foregroundStyle(Color.accentColor)
                                } else if active.phase == "cooling down", let o = ModifierState.origin(active) {
                                    Text("Was on: \(o)").font(.caption).foregroundStyle(.secondary)
                                }
                                Text(model.phaseText(active)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(ModifierText.effects(m)).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        }
                    }
                    if mods.count > 1 {
                        Divider()
                        Text("Combined: " + OverlayText.describe(ModifierEffect.combine(model.modifiersInEffect())))
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            } label: {
                Label("Modifiers", systemImage: "square.stack.3d.up")
            }
        }
    }
}

// MARK: - Unsaved edits

private struct TracksUnsavedEdit: ViewModifier {
    @Environment(AppModel.self) private var model
    let key: String, name: String, dirty: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: dirty, initial: true) { _, d in model.setUnsaved(key: key, name: name, dirty: d) }
            .onChange(of: name) { _, n in if dirty { model.setUnsaved(key: key, name: n, dirty: true) } }
            .onDisappear { model.setUnsaved(key: key, name: name, dirty: false) }
    }
}

extension View {
    /// Tells the model while this editor has unsaved changes, so leaving it asks first.
    func tracksUnsavedEdit(key: String, name: String, dirty: Bool) -> some View {
        modifier(TracksUnsavedEdit(key: key, name: name, dirty: dirty))
    }
}

/// "Discard unsaved changes?" for navigation started while an editor is dirty.
struct DiscardChangesAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.alert("Discard unsaved changes to “\(model.unsavedEdit?.name ?? "this item")”?",
                      isPresented: Binding(get: { model.pendingNavigation != nil },
                                           set: { if !$0 { model.resolvePendingNavigation(discard: false) } })) {
            Button("Discard", role: .destructive) { model.resolvePendingNavigation(discard: true) }
            Button("Keep Editing", role: .cancel) { model.resolvePendingNavigation(discard: false) }
        } message: { Text("Your changes haven't been saved.") }
    }
}

// MARK: - Learn mode

/// A busy process no workload rule knows: add it as a workload for a modifier, or dismiss it.
struct SuggestionDetail: View {
    @Environment(AppModel.self) private var model
    let suggestion: WorkloadSuggestion
    /// Selects another item afterwards ("m:<modifier>" after adding, nil after dismissing).
    let select: (String?) -> Void
    private let modifierState = State(wrappedValue: BuiltIn.build.id)

    var body: some View {
        let s = suggestion
        let mods = (model.config?.modifiers ?? []).filter { $0.id != BuiltIn.boost.id && $0.raisesSpeed }
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label(s.name, systemImage: "lightbulb").font(.title2.bold())
                    Text("Worked hard for \(formatDuration(s.heavySeconds)) in total (peak \(Int(s.peakCPU)) % CPU), but no workload rule knows it. "
                         + "Add it so a modifier switches on while it runs, cooling early instead of waiting for the heat.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text("Last busy \(Date(timeIntervalSinceReferenceDate: s.lastSeen), format: .relative(presentation: .named)).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Add as a workload") {
                Picker("Switches on", selection: modifierState.projectedValue) {
                    ForEach(mods) { m in Text(m.name).tag(m.id) }
                }
                Text("It joins the rule “Learned: \(model.config?.modifier(modifierState.wrappedValue)?.name ?? modifierState.wrappedValue)” (\(Int(WorkloadLearner.heavyCPU)) % CPU for 5 s); edit it under Modifiers.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Dismiss") { update { $0.dismissSuggestion(s.name) }; select(nil) }
                    Button("Add") {
                        let mod = modifierState.wrappedValue
                        update { $0.addLearnedWorkload(s.name, modifier: mod) }
                        select("m:" + mod)
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func update(_ change: @escaping (inout ThermalConfig) -> Void) {
        Task {
            do { try await model.updateConfig(change) } catch { model.report(error) }
        }
    }
}
