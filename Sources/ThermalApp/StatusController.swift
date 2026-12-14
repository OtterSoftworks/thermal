// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Observation
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private var status: StatusController?
    /// URLs that arrive before launch finishes (a cold launch by `open thermal://…`).
    private var pendingURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        status = StatusController(model: model)
        if !pendingURLs.isEmpty {
            let urls = pendingURLs
            pendingURLs = []
            application(NSApp, open: urls)
        }
        HotKeyCenter.shared.onPress = { [weak self] key in self?.perform(key.action) }
        HotKeyCenter.shared.registerAll()
        if NotificationKind.allCases.contains(where: { model.notifier.isOn($0) }) { model.notifier.requestAuthorization() }
    }

    /// thermal:// URLs (Shortcuts "Open URL", `open thermal://boost`, launchers).
    func application(_ application: NSApplication, open urls: [URL]) {
        guard status != nil else { pendingURLs += urls; return }
        for url in urls {
            guard let action = AppAction(url: url) else { NSLog("Thermal: ignored URL \(url)"); continue }
            if action.changesFans && !AppAction.linksAllowed {
                // Not allowed: show where to allow it instead of acting.
                NSLog("Thermal: link control is off; ignored \(url)")
                model.page = .settings
                status?.showMainWindow()
                continue
            }
            perform(action)
        }
    }

    private func perform(_ action: AppAction) {
        action.perform(model: model) { [weak self] page in
            if let page { self?.model.page = page }
            self?.status?.showMainWindow()
        }
    }
}

/// Owns the menu bar item, its popover and the main window.
///
/// The label is set directly on the NSStatusBarButton (image + title) rather than through
/// SwiftUI's MenuBarExtra, whose label re-render cost ~20 ms of CPU per change. The window's
/// SwiftUI content is created on open and released on close.
@MainActor
final class StatusController: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private let model: AppModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
        super.init()

        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }

        popover.behavior = .transient
        popover.delegate = self

        render()
        observeLabel()
    }

    // MARK: Label

    private func render() {
        guard let button = item.button else { return }
        let image = NSImage(systemSymbolName: model.labelSymbol, accessibilityDescription: "Thermal")
        image?.isTemplate = true
        button.image = image
        button.title = model.labelText.isEmpty ? "" : " " + model.labelText
        button.setAccessibilityLabel(model.labelAccessibility)
    }

    /// Re-renders only when labelSymbol/labelText change (they are throttled in AppModel).
    private func observeLabel() {
        withObservationTracking {
            _ = model.labelSymbol
            _ = model.labelText
            _ = model.labelAccessibility
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.render()
                self?.observeLabel()
            }
        }
    }

    // MARK: Popover

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = item.button {
            // Created per opening and released on close: a live-but-hidden SwiftUI view would
            // keep re-rendering on every status update.
            let content = NSHostingController(rootView: MenuContent(openMain: { [weak self] in self?.showMainWindow() })
                .environment(model))
            content.sizingOptions = .preferredContentSize
            popover.contentViewController = content
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverWillShow(_ notification: Notification) { model.menuOpen = true }
    func popoverDidClose(_ notification: Notification) {
        model.menuOpen = false
        popover.contentViewController = nil
    }

    // MARK: Main window

    func showMainWindow() {
        popover.performClose(nil)
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 920, height: 620),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false)
            w.title = "Thermal"
            w.isReleasedWhenClosed = false
            w.contentMinSize = NSSize(width: 760, height: 520)
            w.contentViewController = NSHostingController(rootView: MainWindow().environment(model))
            w.setContentSize(NSSize(width: 920, height: 620))
            w.center()
            w.setFrameAutosaveName("ThermalMain")
            w.delegate = self
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.windowVisible = false
        model.sensorsVisible = false
        // Release the SwiftUI hierarchy (and its charts) until the window is opened again.
        DispatchQueue.main.async { [weak self] in
            self?.window?.contentViewController = nil
            self?.window = nil
        }
    }
}
