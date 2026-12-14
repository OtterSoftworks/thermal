// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ServiceManagement

// Used by the uninstaller: remove the login item (it belongs to this app) and quit.
if CommandLine.arguments.contains("--unregister-login-item") {
    try? SMAppService.mainApp.unregister()
    exit(0)
}

// Pure AppKit entry point: the status item is an NSStatusItem (cheap to update) and SwiftUI is
// used only inside the popover and the window. See StatusController.
let app = NSApplication.shared
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
