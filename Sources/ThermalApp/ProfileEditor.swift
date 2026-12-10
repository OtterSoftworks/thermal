import AppKit
import Charts
import SwiftUI
import ThermalCore
import UniformTypeIdentifiers

// MARK: - Profiles page

/// Profiles list + editor. Edits happen on a draft and are sent to the daemon on Save, so a
/// half-dragged curve never drives the fans.
struct ProfilesPage: View {
    @Environment(AppModel.self) private var model
    // No @State macro without Xcode (see MainWindow).
    private let selectionState = State<String?>(wrappedValue: nil)
    private var selection: String? { selectionState.wrappedValue }
    private let errorState = State<String?>(wrappedValue: nil)

    var body: some View {
        let profiles = model.config?.profiles ?? []
        let selectedID = selection ?? model.status?.profileID
        HSplitView {
            VStack(spacing: 0) {
                List(selection: selectionState.projectedValue) {
                    Section("Built-in") {
                        ForEach(profiles.filter { isBuiltIn($0.id) }) { row($0) }
                    }
                    let custom = profiles.filter { !isBuiltIn($0.id) }
                    if !custom.isEmpty {
                        Section("Yours") { ForEach(custom) { row($0) } }
                    }
                }
                Divider()
                HStack(spacing: 4) {
                    Button { duplicate(selectedID) } label: { Image(systemName: "plus.square.on.square") }
                        .help("Duplicate the selected profile")
                    Button { delete(selectedID) } label: { Image(systemName: "minus") }
                        .help("Delete (your own profiles only, not the active one)")
                        .disabled(selectedID.map { isBuiltIn($0) || $0 == model.status?.profileID } ?? true)
                    Spacer()
                    Menu {
                        Button("Import profile…") { importProfile() }
                        Button("Export selected profile…") { exportProfile(selectedID) }
                    } label: { Image(systemName: "square.and.arrow.up.on.square") }
                        .menuStyle(.borderlessButton).fixedSize()
                }
                .buttonStyle(.borderless)
                .padding(6)
            }
            .frame(minWidth: 190, maxWidth: 250)

            if let id = selectedID, let p = profiles.first(where: { $0.id == id }) {
                ProfileEditor(stored: p, error: errorState.projectedValue)
                    .id(p) // fresh draft whenever the stored profile changes (switch or save)
            } else {
                ContentUnavailableView("Select a profile", systemImage: "slider.horizontal.3")
            }
        }
        .alert("Couldn't save", isPresented: Binding(get: { errorState.wrappedValue != nil },
                                                    set: { if !$0 { errorState.wrappedValue = nil } })) {
            Button("OK") {}
        } message: { Text(errorState.wrappedValue ?? "") }
    }

    private func row(_ p: Profile) -> some View {
        HStack {
            Label(p.name, systemImage: p.symbol)
            Spacer()
            if p.id == model.status?.profileID {
                Text("active").font(.caption).foregroundStyle(.secondary)
            }
        }
        .tag(p.id)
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
        selectionState.wrappedValue = copy.id
    }

    private func delete(_ id: String?) {
        guard let id, !isBuiltIn(id), id != model.status?.profileID else { return }
        save { $0.profiles.removeAll { $0.id == id } }
        selectionState.wrappedValue = model.status?.profileID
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
            selectionState.wrappedValue = p.id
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
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    linkToggle
                    if draft.fans.count <= 1 {
                        FanModeEditor(title: "All fans", mode: modeBinding(0), liveFan: model.status?.fans.first,
                                      isActive: isActive)
                    } else {
                        ForEach(0..<fanCount, id: \.self) { i in
                            FanModeEditor(title: fanName(i), mode: modeBinding(i),
                                          liveFan: model.status?.fans.first { $0.index == i }, isActive: isActive)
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
    let liveFan: FanStatus?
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
                    Text("macOS controls this fan: off at idle, ramping late (Apple kept the fans off up to ~69 °C under full load on this Mac).")
                        .font(.callout).foregroundStyle(.secondary)
                case .fixed(let p):
                    HStack {
                        Slider(value: Binding(get: { p }, set: { mode = .fixed(percent: $0.rounded()) }), in: 0...100, step: 5)
                        Text("\(Int(p)) %").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                    if let f = liveFan {
                        Text("≈ \(Int(rpm(forPercent: p, min: f.minRPM, max: f.maxRPM))) rpm")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .curve(let c):
                    CurveEditor(curve: Binding(get: { c }, set: { mode = .curve($0) }), liveFan: liveFan, isActive: isActive)
                }
            }
            .padding(6)
        } label: {
            Text(title).font(.headline)
        }
    }
}

// MARK: - Curve

struct CurveEditor: View {
    @Environment(AppModel.self) private var model
    @Binding var curve: Curve
    let liveFan: FanStatus?
    let isActive: Bool
    private let draggingState = State<Int?>(wrappedValue: nil)
    private let advancedState = State(wrappedValue: false)

    static let tempRange: ClosedRange<Double> = 30...105

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            chart.frame(height: 260)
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
                            Text("Custom: \(curve.source.inputs.joined(separator: " + ")) (\(curve.source.aggregate.rawValue))").tag(curve.source)
                        }
                    }
                    .labelsHidden().fixedSize()
                }
            }

            DisclosureGroup("Advanced response", isExpanded: advancedState.projectedValue) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    numberRow("Smoothing", value: $curve.smoothingSeconds, range: 0...30, step: 1, unit: "s",
                              help: "Averages the input over this time; higher ignores short spikes.")
                    numberRow("Hysteresis", value: $curve.hysteresis, range: 0...10, step: 0.5, unit: "°C",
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

    private func display(_ c: Double) -> Double { model.useFahrenheit ? c * 9 / 5 + 32 : c }
    private func celsius(fromDisplay v: Double) -> Double { model.useFahrenheit ? (v - 32) * 5 / 9 : v }

    private var liveInput: Double? {
        guard let st = model.status else { return nil }
        return curve.source == .hotspot ? st.hotspot : (st.typical ?? st.hotspot)
    }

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
                LineMark(x: .value("Temperature", display(item.point.celsius)), y: .value("Fan", item.point.percent))
                    .interpolationMethod(.linear)
            }
            if let last = pts.last {
                LineMark(x: .value("Temperature", display(last.point.celsius)), y: .value("Fan", last.point.percent))
                LineMark(x: .value("Temperature", hi), y: .value("Fan", last.point.percent))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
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
            if let t = liveInput {
                RuleMark(x: .value("Now", display(min(max(t, Self.tempRange.lowerBound), Self.tempRange.upperBound))))
                    .foregroundStyle(.orange.opacity(0.6))
                    .annotation(position: .top, alignment: .leading) {
                        Text("now \(model.temp(t))").font(.caption2).foregroundStyle(.orange)
                    }
                if isActive, let f = liveFan, f.control == "manual", f.maxRPM > f.minRPM {
                    PointMark(x: .value("Now", display(t)),
                              y: .value("Fan", max(0, (f.actualRPM - f.minRPM) / (f.maxRPM - f.minRPM) * 100)))
                        .foregroundStyle(.orange).symbolSize(120)
                }
            }
        }
        .chartXScale(domain: lo...hi)
        .chartYScale(domain: 0...100)
        .chartXAxisLabel(model.useFahrenheit ? "°F" : "°C")
        .chartYAxisLabel("fan % of range")
        .chartOverlay { proxy in
            GeometryReader { geo in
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
                ForEach(sortedPoints, id: \.index) { item in
                    HStack {
                        Stepper(value: Binding(get: { item.point.celsius },
                                               set: { movePoint(item.index, celsius: $0, percent: item.point.percent) }),
                                in: Self.tempRange, step: 1) {
                            Text(model.temp(item.point.celsius)).monospacedDigit().frame(width: 60, alignment: .trailing)
                        }
                        Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                        Stepper(value: Binding(get: { item.point.percent },
                                               set: { movePoint(item.index, celsius: item.point.celsius, percent: $0) }),
                                in: 0...100, step: 5) {
                            Text("\(Int(item.point.percent)) %").monospacedDigit().frame(width: 48, alignment: .trailing)
                        }
                        if let f = liveFan {
                            Text("≈ \(Int(rpm(forPercent: item.point.percent, min: f.minRPM, max: f.maxRPM))) rpm")
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Spacer()
                        Button { removePoint(item.index) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).disabled(curve.points.count <= 2)
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    private func numberRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double,
                           unit: String, help: String) -> some View {
        GridRow {
            Text(title)
            Stepper(value: value, in: range, step: step) {
                Text("\(value.wrappedValue.formatted(.number.precision(.fractionLength(0...1)))) \(unit)")
                    .monospacedDigit().frame(width: 64, alignment: .trailing)
            }
            Text(help).font(.caption).foregroundStyle(.secondary)
        }
    }
}
