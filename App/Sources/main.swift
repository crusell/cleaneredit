import AppKit

// No storyboard or nib (PLAN 3.10, 3.12 Startup).
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
