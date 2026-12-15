import AppKit
import Foundation

@MainActor
final class ProactiveWatcher {
    private var timer: Timer?
    private var lastTriggerAt: Date = .distantPast
    private var recentMessages: [String: Date] = [:]
    private var isEvaluating = false

    private let excludedBundles: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "us.zoom.xos",
        "com.apple.FaceTime",
        "com.microsoft.teams2",
        "com.cisco.webexmeetingsapp",
        "com.hnc.Discord",
    ]

    var onProactiveDecision: ((ProactiveDecision) -> Void)?

    func start(
        intervalSec: TimeInterval = 22.0,
        evaluateHandler: @escaping (_ activeApp: String, _ windowTitle: String) async -> ProactiveDecision?
    ) {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: intervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.tick(evaluateHandler: evaluateHandler)
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick(evaluateHandler: @escaping (_ activeApp: String, _ windowTitle: String) async -> ProactiveDecision?) async {
        guard !isEvaluating else { return }
        guard Date().timeIntervalSince(lastTriggerAt) >= 240.0 else { return }
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let bundle = front.bundleIdentifier ?? ""
        if excludedBundles.contains(bundle) { return }
        let appName = front.localizedName ?? ""
        if appName.isEmpty || appName == "Dash" { return }

        isEvaluating = true
        defer { isEvaluating = false }

        guard let decision = await evaluateHandler(appName, "") else { return }
        guard decision.shouldSpeak, decision.confidence >= 0.80, !decision.message.isEmpty else { return }

        let key = decision.message.lowercased()
        if let prev = recentMessages[key], Date().timeIntervalSince(prev) < 1200.0 {
            return
        }
        recentMessages[key] = Date()
        lastTriggerAt = Date()
        onProactiveDecision?(decision)
    }
}
