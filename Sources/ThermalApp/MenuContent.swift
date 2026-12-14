// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import ThermalCore

/// The menu bar popover. Mirrors what a native menu offers (fans, profiles, quit) and adds the
/// "why" line, temperatures, boost and modifiers.
struct MenuContent: View {
    @Environment(AppModel.self) private var model
    let openMain: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ConflictBanner().padding(.horizontal, 12).padding(.top, 10)
            SelfCheckBanner().padding(.horizontal, 12).padding(.top, 6)
            VersionBanner().padding(.horizontal, 12).padding(.top, 6)
            ActionErrorBanner().padding(.horizontal, 12).padding(.top, 6)
            if let st = model.status {
                header(st)
                Divider().padding(.vertical, 6)
                fans(st)
                Divider().padding(.vertical, 6)
                temperatures(st)
                Divider().padding(.vertical, 6)
                profiles(st)
                Divider().padding(.vertical, 6)
                boostAndModifiers(st)
            } else {
                unavailable
            }
            Divider().padding(.vertical, 6)
            MenuRow("Open Thermal…", systemImage: "macwindow", action: openMain)
            MenuRow("About Thermal", systemImage: "info.circle") {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.orderFrontStandardAboutPanel(options: [
                    .credits: NSAttributedString(string: "Smarter, quiet-first fan control: curves on CPU/GPU averages, workload detection, automation rules and a 24-hour history.\nDaemon: /Library/Logs/Thermal/thermald.log · CLI: fanctl",
                                                 attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]),
                ])
            }
            MenuRow("Quit Thermal", systemImage: "power") { NSApp.terminate(nil) }
            Text("Quitting the app leaves fan control running.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 8)
                .padding(.top, 2)
        }
        .padding(8)
        .frame(width: 320)
    }

    // MARK: Sections

    private func header(_ st: ThermalStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(st.profileName).font(.headline)
                Spacer()
                if st.emergency {
                    Label("Emergency", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.red)
                }
            }
            Text(st.reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 8)
    }

    private func fans(_ st: ThermalStatus) -> some View {
        VStack(spacing: 6) {
            if st.fans.isEmpty {
                Label("This Mac has no fans: Thermal only shows temperatures.", systemImage: "fan.slash")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(st.fans, id: \.index) { fan in
                FanRow(fan: fan, pinned: st.overrides[fan.index] != nil)
            }
            if st.fans.count > 1 { FanLockRow() }
            if !st.overrides.isEmpty {
                MenuRow("Clear manual fan settings", systemImage: "arrow.uturn.backward") { model.clearOverrides() }
            }
        }
    }

    private func temperatures(_ st: ThermalStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(model.temp(st.hotspotSmoothed ?? st.hotspot) + (st.hotspotTrend?.arrow ?? "")).font(.title2.monospacedDigit().weight(.semibold))
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(st.hotspotSource ?? "–") average").font(.callout)
                    Text(trendText(st, model: model)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 0) {
                ForEach([("CPU", "cpu"), ("GPU", "gpu")], id: \.1) { title, g in
                    let idle = !(st.activeGroups ?? Array(st.groups.keys)).contains(g) && g != "cpu"
                    TempCell(title: idle ? "\(title) · idle" : title,
                             value: model.temp(st.displayGroups?[g] ?? st.groups[g]?.mean))
                }
                TempCell(title: "Hot spot", value: model.temp(st.displayPeaks?["cpu"] ?? st.hotspot))
            }
        }
        .padding(.horizontal, 8)
    }

    private func profiles(_ st: ThermalStatus) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionTitle("Profile")
            ForEach(model.config?.profiles ?? []) { p in
                MenuRow(p.name, systemImage: p.symbol, checked: p.id == st.profileID) { model.setProfile(p.id) }
            }
        }
    }

    private func boostAndModifiers(_ st: ThermalStatus) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionTitle("Boost")
            if let left = model.boostRemaining {
                MenuRow("Stop boost (\(formatDuration(left)) left)", systemImage: "wind") { model.boost(seconds: nil) }
            } else {
                HStack(spacing: 6) {
                    ForEach([(5, "5 min"), (15, "15 min"), (60, "1 hour")], id: \.0) { minutes, title in
                        Button(title) { model.boost(seconds: Double(minutes) * 60) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
            }
            let modifiers = (model.config?.modifiers ?? []).filter { $0.id != BuiltIn.boost.id }
            if !modifiers.isEmpty {
                SectionTitle("Modifiers").padding(.top, 4)
                ForEach(modifiers) { m in
                    let entry = st.modifiers.first { $0.id == m.id }
                    MenuRow(m.name + (model.isModifierAuto(m.id) ? " · auto" : "")
                        + (entry.map { $0.phase == "cooling down" ? " · " + model.phaseText($0) : ($0.because.map { " · " + $0 } ?? "") } ?? ""),
                        systemImage: m.maxPercent != nil ? "speaker.wave.1" : "hammer",
                        checked: model.isModifierOn(m.id)) {
                            model.setModifier(m.id, on: !model.isModifierOn(m.id))
                        }
                }
            }
        }
    }

    private var unavailable: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Fan control unavailable", systemImage: "fan.slash").font(.headline)
            Text(model.error ?? "Connecting…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
    }
}

// MARK: - Components

struct FanRow: View {
    @Environment(AppModel.self) private var model
    let fan: FanStatus
    let pinned: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "fan")
                .foregroundStyle(fan.actualRPM > 0 ? .primary : .tertiary)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(fan.name).font(.callout)
                    Spacer()
                    Text(rpmText(fan.actualRPM)).font(.callout.monospacedDigit())
                }
                ProgressView(value: fanFraction(fan))
                    .progressViewStyle(.linear)
                    .tint(fan.control == "manual" ? .accentColor : .secondary)
                Text(controlText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(fan.name)
            .accessibilityValue("\(rpmText(fan.actualRPM)), \(controlText)")
            Menu {
                Button("Follow profile") { model.setFan(fan.index, mode: nil) }
                Button("macOS automatic") { model.setFan(fan.index, mode: .system) }
                Divider()
                ForEach([25, 50, 75, 100], id: \.self) { p in
                    Button("\(p) %") { model.setFan(fan.index, mode: .fixed(percent: Double(p))) }
                }
            } label: {
                Image(systemName: pinned ? "pin.fill" : "ellipsis.circle")
                    .accessibilityLabel("\(fan.name) speed\(pinned ? ", set by hand" : "")")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 8)
    }

    private var controlText: String {
        switch fan.control {
        case "manual": return (pinned ? "Pinned · " : "") + fan.source
        case "unlocking": return "Taking control…"
        default: return "macOS automatic"
        }
    }
}

struct TempCell: View {
    let title: String
    let value: String

    var body: some View {
        VStack(spacing: 1) {
            Text(value).font(.title3.monospacedDigit())
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.bottom, 2)
    }
}

/// A menu-like row with hover highlight.
struct MenuRow: View {
    let title: String
    let systemImage: String
    var checked = false
    let action: () -> Void
    private let hoveringState = State(wrappedValue: false) // see MainWindow: no @State macro without Xcode
    private var hovering: Bool { hoveringState.wrappedValue }

    init(_ title: String, systemImage: String, checked: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.checked = checked
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage).frame(width: 16)
                Text(title)
                Spacer()
                if checked { Image(systemName: "checkmark").font(.caption.bold()) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Color.primary.opacity(0.1) : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hoveringState.wrappedValue = $0 }
    }
}

/// "rising 4 °C/min", "falling 2 °C/min" or "stable", in the user's unit.
@MainActor
func trendText(_ st: ThermalStatus, model: AppModel) -> String {
    guard let trend = st.hotspotTrend, trend != .stable, let rate = st.hotspotRate else { return "stable" }
    return "\(trend.rawValue) \(model.tempDelta(abs(rate)))/min"
}

/// "Locked together" state of the fans, with a one-click toggle.
struct FanLockRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let locked = model.fansLocked
        HStack(spacing: 6) {
            Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                .foregroundStyle(locked ? Color.secondary : Color.orange)
            Text(locked ? "Fans locked together" : "Fans controlled independently")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(locked ? "Unlock" : "Lock together") { model.setFansLocked(!locked) }
                .buttonStyle(.link).font(.caption)
                .help(locked ? "Give each fan its own setting in the active profile (edit them under Profiles)"
                    : "Both fans use the left fan's setting again")
        }
        .padding(.horizontal, 8).padding(.vertical, 2)
    }
}

/// Warns when another fan tool runs or something overwrites our fan targets.
struct ConflictBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let c = model.summary?.conflicts, !c.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Another fan tool is active").font(.callout.weight(.semibold))
                    Text(c.joined(separator: ", ") + ". Two tools writing fan speeds fight each other; quit the other one (or turn its fan control off).")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        }
    }
}

/// The last failed action, shown for a while (dismissable).
struct ActionErrorBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let message = model.actionError {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button { model.dismissActionError() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.12)))
        }
    }
}

/// Shown when the last self-check failed (e.g. after a macOS update changed the fan handover).
/// The daemon runs another version than the app (e.g. only one of them was updated), or the
/// saved settings were reset.
struct VersionBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let summary = model.summary, let note = ThermalVersion.mismatch(daemon: summary.daemonVersion) ?? summary.configNotice {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                Text(note).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        }
    }
}

struct SelfCheckBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let failure = model.summary?.selfTestFailure {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "stethoscope").foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Fan control self-check failed").font(.callout.weight(.semibold))
                    Text(failure + ". macOS keeps managing the fans where Thermal can't. Settings › Self-check has details.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.10)))
        }
    }
}

/// Settings: run the self-check and show the last result.
struct SelfCheckView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let report = model.status?.selfTest
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Spins the fans up for a few seconds, then hands them back to macOS, to confirm fan control works. Runs by itself after each macOS update.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(report?.running == true ? "Running…" : "Run Self-Check") { model.runSelfTest() }
                    .disabled(report?.running == true || model.status == nil)
            }
            if let report {
                HStack(spacing: 6) {
                    switch report.passed {
                    case true?: Label("Passed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case false?: Label("Failed", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    case nil: Label("Running", systemImage: "hourglass")
                    }
                    Text(report.started, format: .dateTime.day().month().hour().minute())
                        .foregroundStyle(.secondary)
                    if report.automatic { Text("· after a macOS update").foregroundStyle(.secondary) }
                }
                .font(.callout)
                ForEach(Array(report.steps.enumerated()), id: \.offset) { _, step in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: step.ok ? "checkmark" : "xmark").foregroundStyle(step.ok ? .green : .red)
                        Text(step.name).frame(width: 150, alignment: .leading)
                        Text(step.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                }
            }
        }
    }
}
