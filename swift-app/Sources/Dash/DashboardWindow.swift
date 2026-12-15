import AppKit
import SwiftUI

@MainActor
final class DashboardWindowController: NSWindowController, NSWindowDelegate {
    private weak var appState: DashAppState?

    init(state: DashAppState) {
        self.appState = state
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
        win.delegate = self
        state.dashboardVisible = win.isVisible
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showAndFocus() {
        let shouldHideDock = appState?.settings.hideDockIcon ?? true
        NSApp.setActivationPolicy(shouldHideDock ? .accessory : .regular)
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        appState?.dashboardVisible = true
    }

    func windowWillClose(_ notification: Notification) {
        appState?.dashboardVisible = false
        if appState?.settings.hideDockIcon ?? true {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        appState?.dashboardVisible = false
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        appState?.dashboardVisible = true
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let win = window else { return }
        appState?.dashboardVisible = win.isVisible && win.occlusionState.contains(.visible)
    }
}
