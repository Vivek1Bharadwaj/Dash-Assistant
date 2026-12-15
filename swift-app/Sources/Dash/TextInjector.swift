import AppKit
import Carbon.HIToolbox
import Foundation

@MainActor
final class TextInjector {
    private struct SavedPasteboardItem {
        let payloads: [(NSPasteboard.PasteboardType, Data)]
    }

    var onDebugLog: ((String) -> Void)?

    /// Injects text at the current cursor via Cmd+V. Returns false if Accessibility is untrusted (text stays on clipboard).
    @discardableResult
    func injectText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let trusted = AXIsProcessTrusted()
        let pasteboard = NSPasteboard.general
        let saved = trusted ? snapshotPasteboard(pasteboard) : []

        pasteboard.clearContents()
        pasteboard.setString(trimmed, forType: .string)
        let injectedChangeCount = pasteboard.changeCount

        guard trusted else {
            let postEvent = CGPreflightPostEventAccess()
            onDebugLog?("TextInjector kept \(trimmed.count) chars on clipboard (axTrusted=\(trusted), postEvent=\(postEvent); Cmd+V skipped)")
            return false
        }

        let charCount = trimmed.count
        // Wait 50ms off main thread so physical Right Option release events settle before synthetic Cmd+V fires.
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.05) { [weak self] in
            Self.postCommandV()
            DispatchQueue.main.async {
                self?.onDebugLog?("TextInjector posted Cmd+V for \(charCount) chars")
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.80) { [weak self] in
            if pasteboard.changeCount == injectedChangeCount {
                self?.restorePasteboard(pasteboard, items: saved)
            }
        }
        return true
    }

    private func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [SavedPasteboardItem] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.map { item in
            var payloads: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                if let data = item.data(forType: type) {
                    payloads.append((type, data))
                }
            }
            return SavedPasteboardItem(payloads: payloads)
        }
    }

    private func restorePasteboard(_ pasteboard: NSPasteboard, items: [SavedPasteboardItem]) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        var restoredItems: [NSPasteboardItem] = []
        for saved in items where !saved.payloads.isEmpty {
            let pbItem = NSPasteboardItem()
            for (type, data) in saved.payloads {
                pbItem.setData(data, forType: type)
            }
            restoredItems.append(pbItem)
        }
        if !restoredItems.isEmpty {
            pasteboard.writeObjects(restoredItems)
        }
    }

    private nonisolated static func postCommandV() {
        guard let src = CGEventSource(stateID: .privateState) else { return }
        let keyV = CGKeyCode(kVK_ANSI_V)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: true) {
            down.flags = .maskCommand
            down.post(tap: .cgSessionEventTap)
        }
        usleep(12_000)
        if let up = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: false) {
            up.flags = .maskCommand
            up.post(tap: .cgSessionEventTap)
        }
    }
}
