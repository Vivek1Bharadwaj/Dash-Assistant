import AppKit
import SwiftUI

@MainActor
final class DashboardWindowController: NSWindowController {
    init(state: DashAppState) {
        let rootView = DashboardRootView(state: state)
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "Dash"
        win.setContentSize(NSSize(width: 980, height: 680))
        win.minSize = NSSize(width: 780, height: 540)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.center()
        super.init(window: win)
        win.isReleasedWhenClosed = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showAndFocus() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
