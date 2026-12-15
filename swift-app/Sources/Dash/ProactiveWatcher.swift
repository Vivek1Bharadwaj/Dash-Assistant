import AppKit
import Foundation

@MainActor
final class ProactiveWatcher {
    private var timer: Timer?
    private var cooldownSec: TimeInterval = 40.0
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
        checkIntervalSec: TimeInterval = 12.0,
        cooldownSec: TimeInterval = 40.0,
        evaluateHandler: @escaping (_ activeApp: String, _ windowTitle: String) async -> ProactiveDecision?
    ) {
        stop()
        self.cooldownSec = max(20.0, cooldownSec)
        self.lastTriggerAt = Date().addingTimeInterval(-max(0.0, self.cooldownSec - 15.0))
        timer = Timer.scheduledTimer(withTimeInterval: checkIntervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.tick(evaluateHandler: evaluateHandler)
            }
        }
    }

    func updateCooldown(_ seconds: TimeInterval) {
        cooldownSec = max(20.0, seconds)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick(evaluateHandler: @escaping (_ activeApp: String, _ windowTitle: String) async -> ProactiveDecision?) async {
        guard !isEvaluating else { return }
        guard Date().timeIntervalSince(lastTriggerAt) >= cooldownSec else { return }
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let bundle = front.bundleIdentifier ?? ""
        if excludedBundles.contains(bundle) { return }
        let appName = front.localizedName ?? ""
        if appName.isEmpty || appName == "Dash" { return }

        isEvaluating = true
        defer { isEvaluating = false }

        guard let decision = await evaluateHandler(appName, "") else { return }
        guard decision.shouldSpeak, decision.confidence >= 0.55, !decision.message.isEmpty else { return }

        let now = Date()
        recentMessages = recentMessages.filter { now.timeIntervalSince($0.value) < 1800.0 }
        let key = decision.message.lowercased()
        if let prev = recentMessages[key], now.timeIntervalSince(prev) < 900.0 {
            return
        }
        recentMessages[key] = now
        lastTriggerAt = now
        onProactiveDecision?(decision)
    }
}
