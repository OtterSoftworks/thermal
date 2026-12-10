import AppKit
import Charts
import SwiftUI
import ThermalCore

enum Page: String, CaseIterable, Identifiable {
    case overview, sensors, profiles, modifiers, settings
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.33percent"
        case .sensors: "thermometer.medium"
        case .profiles: "slider.horizontal.3"
        case .modifiers: "square.stack.3d.up"
        case .settings: "gearshape"
        }
    }
}

struct MainWindow: View {
    @Environment(AppModel.self) private var model
    // `@State` is a SwiftUI macro on this SDK and its plugin ships only with Xcode, so state is
    // declared as a plain `State` stored property (SwiftUI discovers it the same way).
    private let pageState = State(wrappedValue: Page.overview)
    private var page: Page { pageState.wrappedValue }

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: pageState.projectedValue) { p in
                Label(p.title, systemImage: p.symbol).tag(p)
            }
            .navigationSplitViewColumnWidth(170)
        } detail: {
            Group {
                if model.status == nil && page != .settings {
                    ContentUnavailableView("Fan control unavailable", systemImage: "fan.slash",
                                           description: Text(model.error ?? "Connecting…"))
                } else {
                    switch page {
                    case .overview: OverviewPage()
                    case .sensors: SensorsPage()
                    case .profiles: ProfilesPage()
                    case .modifiers: ModifiersPage()
                    case .settings: SettingsPage()
                    }
                }
            }
            .navigationTitle(page.title)
        }
        .frame(minWidth: 760, minHeight: 520)
        .background(WindowVisibilityObserver { model.windowVisible = $0 })
        .onDisappear { model.windowVisible = false }
    }
}

/// Reports whether the hosting window is actually visible (not closed, minimised or fully
/// covered), so polling and history stop when nobody can see them.
struct WindowVisibilityObserver: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ObservingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ObservingView: NSView {
        var onChange: ((Bool) -> Void)?
        private var tokens: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let window else { onChange?(false); return }
            let report = { [weak self, weak window] in
                guard let window else { return }
                self?.onChange?(window.isVisible && window.occlusionState.contains(.visible))
            }
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { note in
                    if note.name == NSWindow.willCloseNotification { self.onChange?(false) } else { report() }
                })
            }
            report()
        }
    }
}

// MARK: - Overview

struct OverviewPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            if let st = model.status {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(st.profileName).font(.title2.bold())
                            Text(st.reason).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if st.emergency {
                            Label("Emergency cooling", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red).font(.headline)
                        }
                    }

                    HStack(spacing: 12) {
                        ForEach(st.fans, id: \.index) { fan in FanCard(fan: fan) }
                    }

                    GroupBox("Temperatures") {
                        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                            // Fixed rows: never jump in or out. CPU = P + E combined; P/E as detail.
                            GridRow {
                                Text("CPU")
                                Text("avg " + model.temp(st.displayGroups?["cpu"] ?? st.groups["cpu"]?.mean)).monospacedDigit()
                                Text("P " + model.temp(st.displayGroups?["cpu.p"]) + " · E " + model.temp(st.displayGroups?["cpu.e"])
                                     + " · hot spot " + model.temp(st.displayPeaks?["cpu"] ?? st.groups["cpu"]?.max))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            GridRow {
                                let idle = !(st.activeGroups ?? Array(st.groups.keys)).contains("gpu")
                                Text("GPU")
                                Text("avg " + model.temp(st.displayGroups?["gpu"] ?? st.groups["gpu"]?.mean)).monospacedDigit()
                                    .foregroundStyle(idle ? .secondary : .primary)
                                Text(idle ? "idle (powered down)" : "hot spot " + model.temp(st.displayPeaks?["gpu"] ?? st.groups["gpu"]?.max))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            GridRow {
                                Text("Warmest: \(st.hotspotSource ?? "–")").bold()
                                Text(model.temp(st.hotspotSmoothed ?? st.hotspot) + (st.hotspotTrend?.arrow ?? "")).monospacedDigit().bold()
                                Text(trendText(st)).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4)
                    }

                    GroupBox("Last 10 minutes (recorded while this window is open)") {
                        // Reads model.history itself, so the per-second status updates of this page
                        // don't re-render the charts; they redraw only when a point is added (3 s).
                        HistoryCharts()
                            .frame(height: 260)
                            .padding(4)
                    }
                }
                .padding(20)
            }
        }
    }
}

struct FanCard: View {
    @Environment(AppModel.self) private var model
    let fan: FanStatus

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(fan.name, systemImage: "fan").font(.headline)
                    Spacer()
                    Text(fan.control == "manual" ? "Thermal" : fan.control == "unlocking" ? "Taking control…" : "macOS")
                        .font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(fan.control == "manual" ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.15)))
                }
                Text(rpmText(fan.actualRPM)).font(.system(size: 30, weight: .semibold).monospacedDigit())
                ProgressView(value: fanFraction(fan))
                HStack {
                    Text("\(Int(fan.minRPM))–\(Int(fan.maxRPM)) rpm")
                    Spacer()
                    if let t = fan.targetRPM { Text("target \(Int(t))") }
                }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Text(fan.source).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(4)
        }
        .frame(maxWidth: .infinity)
    }
}

struct HistoryCharts: View {
    @Environment(AppModel.self) private var model
    private var points: [HistoryPoint] { model.history }
    private var fahrenheit: Bool { model.useFahrenheit }

    private func t(_ c: Double) -> Double { fahrenheit ? c * 9 / 5 + 32 : c }

    var body: some View {
        if points.count < 2 {
            ContentUnavailableView("Collecting…", systemImage: "chart.xyaxis.line",
                                   description: Text("History is only recorded while this window is visible."))
        } else {
            VStack {
                Chart {
                    // One line per category (averages): which part heats up, and when.
                    ForEach(points) { p in
                        ForEach([("CPU avg", p.cpu), ("GPU avg", p.gpu)], id: \.0) { name, v in
                            if let v {
                                LineMark(x: .value("Time", p.time), y: .value("°", t(v)), series: .value("Series", name))
                                    .foregroundStyle(by: .value("Series", name))
                            }
                        }
                    }
                }
                .chartForegroundStyleScale(["CPU avg": Color.orange, "GPU avg": Color.green])
                .chartYAxisLabel(fahrenheit ? "°F" : "°C")
                Chart {
                    ForEach(points) { p in
                        ForEach(Array(p.rpm.enumerated()), id: \.offset) { i, rpm in
                            LineMark(x: .value("Time", p.time), y: .value("rpm", rpm), series: .value("Fan", "Fan \(i + 1)"))
                                .foregroundStyle(by: .value("Fan", i == 0 ? "Left fan" : "Right fan"))
                        }
                    }
                }
                .chartYAxisLabel("rpm")
            }
        }
    }
}

// MARK: - Sensors

/// A category on the Sensors page, e.g. "CPU performance cores" = cluster summaries + per-core keys.
struct SensorCategory: Identifiable {
    struct Part {
        let title: String
        let itemLabel: String
        let group: String
    }

    let id: String
    let title: String
    let symbol: String
    let parts: [Part]

    static let all: [SensorCategory] = [
        .init(id: "cpu.p", title: "CPU performance cores", symbol: "cpu", parts: [
            .init(title: "Cluster summaries (what Thermal controls on)", itemLabel: "Cluster", group: "cpu.p"),
            .init(title: "Per-core sensors", itemLabel: "Core sensor", group: "cpu.p.core")]),
        .init(id: "cpu.e", title: "CPU efficiency cores", symbol: "cpu", parts: [
            .init(title: "Cluster summaries", itemLabel: "Cluster", group: "cpu.e"),
            .init(title: "Per-core sensors", itemLabel: "Core sensor", group: "cpu.e.core")]),
        .init(id: "gpu", title: "GPU", symbol: "square.grid.3x3.fill", parts: [.init(title: "", itemLabel: "GPU sensor", group: "gpu")]),
        .init(id: "soc", title: "SoC", symbol: "memorychip", parts: [.init(title: "", itemLabel: "SoC sensor", group: "soc")]),
        .init(id: "die", title: "Die (PMU)", symbol: "square.dashed.inset.filled", parts: [.init(title: "", itemLabel: "Die sensor", group: "die")]),
        .init(id: "memory", title: "Memory", symbol: "memorychip.fill", parts: [.init(title: "", itemLabel: "Memory sensor", group: "memory")]),
        .init(id: "storage", title: "SSD", symbol: "internaldrive", parts: [.init(title: "", itemLabel: "SSD sensor", group: "storage")]),
        .init(id: "battery", title: "Battery", symbol: "battery.75percent", parts: [.init(title: "", itemLabel: "Battery sensor", group: "battery")]),
        .init(id: "other", title: "Other", symbol: "thermometer.variable", parts: [.init(title: "", itemLabel: "Sensor", group: "other")]),
    ]
}

/// Readings of one category with statistics. Per-core keys read exactly 40.0 while their core
/// is powered down; those count as idle and are left out of min/avg/max.
struct SensorStats {
    let total: Int
    let idle: Int
    let min: Double?
    let mean: Double?
    let max: Double?

    init(_ readings: [SensorReading]) {
        // Only live readings count: a core that slept while at 74 °C keeps showing that (marked
        // idle) but must not inflate the category's average, minimum or maximum.
        let live = readings.filter { !SensorStats.isIdle($0) && $0.heldSeconds == nil }.map(\.celsius)
        total = readings.count
        idle = readings.filter { SensorStats.isIdle($0) || $0.heldSeconds != nil }.count
        min = live.min()
        max = live.max()
        mean = live.isEmpty ? nil : live.reduce(0, +) / Double(live.count)
    }

    /// Placeholder with no history to show (40.0 while the core sleeps): not a temperature.
    static func isIdle(_ r: SensorReading) -> Bool { r.heldSeconds == nil && SensorHold.isPlaceholder(r) }
}

struct SensorsPage: View {
    @Environment(AppModel.self) private var model
    private let searchState = State(wrappedValue: "")
    private var search: String { searchState.wrappedValue }
    private let expandedState = State<Set<String>>(wrappedValue: [])

    var body: some View {
        let all = model.detail?.sensors ?? []
        let filtered = all.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.id.localizedCaseInsensitiveContains(search)
        }
        let byGroup = Dictionary(grouping: filtered, by: \.group)
        List {
            if model.detail == nil {
                Text("Reading all sensors…").foregroundStyle(.secondary)
            }
            ForEach(SensorCategory.all) { cat in
                let readings = cat.parts.flatMap { byGroup[$0.group] ?? [] }
                if !readings.isEmpty {
                    DisclosureGroup(isExpanded: binding(cat.id)) {
                        ForEach(cat.parts, id: \.group) { part in
                            let items = (byGroup[part.group] ?? []).sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
                            if !items.isEmpty {
                                if !part.title.isEmpty {
                                    PartHeader(title: part.title, stats: SensorStats(items))
                                }
                                ForEach(Array(items.enumerated()), id: \.element.id) { i, r in
                                    SensorRow(reading: r, name: shortName(r, label: part.itemLabel, index: i))
                                }
                            }
                        }
                    } label: {
                        CategoryHeader(category: cat, stats: SensorStats(readings))
                    }
                }
            }
        }
        .searchable(text: searchState.projectedValue, prompt: "Filter sensors (name or key)")
        .onAppear { model.sensorsVisible = true }
        .onDisappear { model.sensorsVisible = false }
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !search.isEmpty || expandedState.wrappedValue.contains(id) },
            set: { open in
                if open { expandedState.wrappedValue.insert(id) } else { expandedState.wrappedValue.remove(id) }
            })
    }

    /// "CPU E-core Te04" → "Core sensor 1"; descriptive names (Battery gas gauge, PMU tdie3) stay.
    private func shortName(_ r: SensorReading, label: String, index: Int) -> String {
        let key = r.id.hasPrefix("smc:") ? String(r.id.dropFirst(4)) : ""
        return !key.isEmpty && r.name.hasSuffix(key) ? "\(label) \(index + 1)" : r.name
    }
}

/// Temperature colour: calm at idle, warning when hot.
func temperatureColor(_ c: Double?) -> Color {
    guard let c else { return .secondary }
    switch c {
    case ..<50: return .primary
    case ..<75: return .primary
    case ..<90: return .orange
    default: return .red
    }
}

/// Horizontal min–max range on a 20–110 °C scale with an average tick.
struct RangeBar: View {
    let stats: SensorStats

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x: (Double) -> CGFloat = { CGFloat(min(max(($0 - 20) / 90, 0), 1)) * w }
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.15))
                if let lo = stats.min, let hi = stats.max {
                    Capsule()
                        .fill(LinearGradient(colors: [.blue, .green, .orange, .red], startPoint: .leading, endPoint: .trailing).opacity(0.8))
                        .mask(alignment: .leading) {
                            Capsule().frame(width: max(x(hi) - x(lo), 4)).offset(x: x(lo))
                        }
                }
                if let mean = stats.mean {
                    Rectangle().fill(Color.primary).frame(width: 2, height: 10).offset(x: x(mean) - 1)
                }
            }
        }
        .frame(width: 120, height: 6)
    }
}

struct CategoryHeader: View {
    @Environment(AppModel.self) private var model
    let category: SensorCategory
    let stats: SensorStats

    var body: some View {
        HStack(spacing: 12) {
            Label(category.title, systemImage: category.symbol).font(.headline)
            Text(countText).font(.caption).foregroundStyle(.secondary)
            Spacer()
            RangeBar(stats: stats)
            StatTriple(stats: stats)
        }
        .padding(.vertical, 3)
    }

    private var countText: String {
        stats.idle > 0 ? "\(stats.total - stats.idle) active · \(stats.idle) idle" : "\(stats.total) sensors"
    }
}

struct PartHeader: View {
    let title: String
    let stats: SensorStats

    var body: some View {
        HStack {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            StatTriple(stats: stats).font(.caption)
        }
        .padding(.top, 6)
    }
}

/// "min 41° · avg 45° · max 52°" with fixed-width columns so rows line up.
struct StatTriple: View {
    @Environment(AppModel.self) private var model
    let stats: SensorStats

    var body: some View {
        HStack(spacing: 10) {
            cell("avg", stats.mean).foregroundStyle(temperatureColor(stats.mean)).fontWeight(.semibold)
            cell("min", stats.min).foregroundStyle(.secondary)
            cell("max", stats.max).foregroundStyle(stats.max.map { $0 >= 75 } == true ? temperatureColor(stats.max) : .secondary)
        }
        .monospacedDigit()
    }

    private func cell(_ label: String, _ v: Double?) -> some View {
        Text("\(label) \(v.map { model.temp($0) } ?? "idle")").frame(width: 78, alignment: .trailing)
    }
}

struct SensorRow: View {
    @Environment(AppModel.self) private var model
    let reading: SensorReading
    let name: String

    var body: some View {
        let idle = SensorStats.isIdle(reading)
        let held = reading.heldSeconds != nil
        HStack {
            Text(name).foregroundStyle(held ? .secondary : .primary)
            Text(reading.id.replacingOccurrences(of: "smc:", with: "").replacingOccurrences(of: "hid:", with: ""))
                .font(.caption.monospaced()).foregroundStyle(.tertiary)
            Spacer()
            if held {
                Label("idle", systemImage: "moon.zzz").font(.caption).foregroundStyle(.tertiary)
                    .help("Powered down: showing its recent average, settling toward its active neighbours")
            }
            Text(idle ? "idle" : model.temp(reading.celsius))
                .monospacedDigit()
                .foregroundStyle(idle || held ? Color.secondary : temperatureColor(reading.celsius))
                .frame(width: 78, alignment: .trailing)
        }
    }
}

// MARK: - Modifiers

struct ModifiersPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            Section {
                Text("Modifiers stack on top of the active profile. Several can be on at once (e.g. Docker + a Rust build); ramp-earlier offsets add up, the highest minimum and the lowest cap win, and safety always overrides. Automatic switching by app detection comes in a later version; scripts can use `fanctl mod <id> on|off`.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(model.config?.modifiers ?? []) { m in
                let entry = model.status?.modifiers.first { $0.id == m.id }
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(m.name).font(.headline)
                            if let entry {
                                Text(model.phaseText(entry)).font(.caption)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                            }
                        }
                        Text(effects(m)).font(.caption).foregroundStyle(.secondary)
                        Text(cooldown(m)).font(.caption).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    if m.id == BuiltIn.boost.id {
                        Button(entry == nil ? "Boost 15 min" : "Stop") {
                            model.boost(seconds: entry == nil ? 900 : nil)
                        }
                    } else {
                        Toggle("", isOn: Binding(get: { model.isModifierOn(m.id) }, set: { model.setModifier(m.id, on: $0) }))
                            .toggleStyle(.switch).labelsHidden()
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func effects(_ m: Modifier) -> String {
        var parts: [String] = []
        if m.minPercent > 0 { parts.append("at least \(Int(m.minPercent)) %") }
        if m.addPercent > 0 { parts.append("+\(Int(m.addPercent)) %") }
        if m.curveOffset > 0 { parts.append("ramps \(Int(m.curveOffset)) °C earlier") }
        if let cap = m.maxPercent { parts.append("at most \(Int(cap)) %") }
        return parts.joined(separator: " · ")
    }

    private func cooldown(_ m: Modifier) -> String {
        let c = m.cooldown
        if c.maxSeconds == 0 { return "Ends immediately when switched off" }
        var s = "After switching off: held \(Int(c.minSeconds)) s minimum"
        if let target = c.untilBelowCelsius { s += ", then until below \(model.temp(target))" }
        return s + ", at most \(formatDuration(c.maxSeconds))"
    }
}

// MARK: - Settings

struct SettingsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Menu bar") {
                Picker("Show", selection: $model.labelStyle) {
                    ForEach(LabelStyle.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Use Fahrenheit", isOn: $model.useFahrenheit)
            }
            Section("App") {
                Toggle("Open Thermal at login", isOn: $model.launchAtLogin)
                Text("Fan control itself runs in the background daemon and keeps working without this app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Handing fans over") {
                TimingEditor()
            }
            Section("Daemon") {
                LabeledContent("Status", value: model.status == nil ? (model.error ?? "Not connected") : "Running")
                LabeledContent("Log", value: "/Library/Logs/Thermal/thermald.log")
                LabeledContent("Config", value: ThermalService.configURL.path)
                if let st = model.status, let hot = st.hotspot {
                    LabeledContent("Safety", value: "All fans to max at \(model.temp(model.config?.safety.triggerCelsius ?? 100)) (hotspot now \(model.temp(hot)))")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Engage delay, release grace and ramp-down rate (config.timing), saved to the daemon.
struct TimingEditor: View {
    @Environment(AppModel.self) private var model
    private let errorState = State<String?>(wrappedValue: nil)

    var body: some View {
        let t = model.config?.effectiveTiming ?? Timing()
        Group {
            row("Take control after", value: t.engageDelaySeconds, range: 0...60, step: 1, unit: "s",
                help: "A curve must want the fans this long first, so short spikes don't take them from macOS.") {
                $0.engageDelaySeconds = $1
            }
            row("Give back to macOS after", value: t.releaseGraceSeconds, range: 0...600, step: 15, unit: "s",
                help: "Fans idle at minimum this long once cool; the next spike then continues smoothly.") {
                $0.releaseGraceSeconds = $1
            }
            row("Slow down at most", value: t.rampDownPercentPerSecond, range: 1...50, step: 1, unit: "%/s",
                help: "How gently fans slow after a boost or a modifier ends (5 %/s: full speed to minimum in 20 s).") {
                $0.rampDownPercentPerSecond = $1
            }
            if let e = errorState.wrappedValue { Text(e).font(.caption).foregroundStyle(.red) }
        }
        .disabled(model.config == nil)
    }

    private func row(_ title: String, value: Double, range: ClosedRange<Double>, step: Double, unit: String,
                     help: String, set: @escaping (inout Timing, Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Stepper(value: Binding(get: { value }, set: { v in save { set(&$0, v) } }), in: range, step: step) {
                LabeledContent(title, value: "\(Int(value)) \(unit)")
            }
            Text(help).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func save(_ change: @escaping (inout Timing) -> Void) {
        Task {
            do {
                try await model.updateConfig { c in
                    var t = c.effectiveTiming
                    change(&t)
                    c.timing = t
                }
                errorState.wrappedValue = nil
            } catch {
                errorState.wrappedValue = error.localizedDescription
            }
        }
    }
}
