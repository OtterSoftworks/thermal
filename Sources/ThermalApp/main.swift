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
