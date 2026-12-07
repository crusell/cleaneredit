import AppKit
import SessionCore
Renderer.prewarm()
// The session manifest is decoded alongside AppKit's launch work (a reset session is deleted before loading).
if LaunchMode.current.usesSession, !CommandLine.arguments.contains("--session-reset"), let root = SessionPaths.root {
    SessionStore.prefetch(directory: root)
}

// No storyboard or nib (PLAN 3.10, 3.12 Startup).
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
