import AppKit
@testable import CleanerEdit

/// Managers made by `attach`, alive for the test run (the session and windows hold them weakly).
@MainActor private var managers: [WindowManager] = []

/// Tests: `session` captures `windows`, in this order, through a window manager of their own.
@MainActor @discardableResult
func attach(_ session: SessionController, _ windows: [MainWindowController]) -> WindowManager {
    let m = WindowManager()
    managers.append(m)
    m.session = session
    session.windows = m
    for wc in windows { m.register(wc) }
    return m
}
