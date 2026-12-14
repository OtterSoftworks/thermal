import AppKit

// Pure AppKit entry point: the status item is an NSStatusItem (cheap to update) and SwiftUI is
// used only inside the popover and the window. See StatusController.
let app = NSApplication.shared
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()

