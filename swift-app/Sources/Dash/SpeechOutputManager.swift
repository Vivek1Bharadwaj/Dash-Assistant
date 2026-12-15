import AVFoundation
import Darwin
import Foundation

@MainActor
final class SpeechOutputManager {
    private var sayProcess: Process?
    private var speechGeneration: UInt64 = 0
    private var currentStreamSession: UInt64 = 0
    private var streamIsOpen = false
    private var sentenceQueue: [String] = []
    private var safetyWorkItem: DispatchWorkItem?
    private var isCurrentlySpeaking = false
    var preferredVoiceName: String = "Tara" {
        didSet { refreshVoiceStatus() }
    }

    var onSpeakingStateChanged: ((Bool) -> Void)?

    private(set) var activeEnglishVoiceName: String = "Tara"
    private(set) var activeSpokenLowerText: String = ""

    var isSpeaking: Bool {
        isCurrentlySpeaking || (sayProcess?.isRunning == true)
    }

    func refreshVoiceStatus() {
        if let picked = Self.bestAvailableSayVoice(preferred: preferredVoiceName) {
            activeEnglishVoiceName = picked
        } else {
            activeEnglishVoiceName = "System Default"
        }
    }

    static func bestAvailableSayVoice(preferred: String = "Tara") -> String? {
        let available = AVSpeechSynthesisVoice.speechVoices()
        let cleanPref = preferred.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !cleanPref.isEmpty,
           let matched = available.first(where: { $0.name.lowercased() == cleanPref || $0.name.lowercased().contains(cleanPref) }) {
            return matched.name
        }
        let lowerNames = available.map { $0.name.lowercased() }
        if lowerNames.contains(where: { $0.contains("tara") }) { return "Tara" }
        if lowerNames.contains(where: { $0.contains("isha") }) { return "Isha" }
        if lowerNames.contains(where: { $0.contains("samantha") }) { return "Samantha" }
        if lowerNames.contains(where: { $0.contains("daniel") }) { return "Daniel" }
        return nil
    }

    func beginStreamingSession() -> UInt64 {
        stop()
        speechGeneration &+= 1
        currentStreamSession = speechGeneration
        streamIsOpen = true
        activeSpokenLowerText = ""
        sentenceQueue.removeAll(keepingCapacity: false)
        return currentStreamSession
    }

    func enqueueSentence(_ rawText: String, session: UInt64) {
        guard session == currentStreamSession, streamIsOpen else { return }
        let cleaned = Self.normalizeSpeechText(rawText)
        guard !cleaned.isEmpty else { return }

        activeSpokenLowerText += " " + cleaned.lowercased()
        sentenceQueue.append(cleaned)
        drainQueueIfNeeded(session: session)
    }

    func finishStreamingSession(_ session: UInt64) {
        guard session == currentStreamSession else { return }
        streamIsOpen = false
        if sayProcess == nil && sentenceQueue.isEmpty {
            markFinishedSpeaking()
        }
    }

    @discardableResult
    func speak(_ text: String) -> Bool {
        let cleaned = Self.normalizeSpeechText(text)
        guard !cleaned.isEmpty else { return false }
        let session = beginStreamingSession()
        enqueueSentence(cleaned, session: session)
        finishStreamingSession(session)
        return isCurrentlySpeaking
    }

    func stop() {
        speechGeneration &+= 1
        currentStreamSession = speechGeneration
        streamIsOpen = false
        sentenceQueue.removeAll(keepingCapacity: false)
        safetyWorkItem?.cancel()
        safetyWorkItem = nil
        terminateSayProcessNonBlocking()
        if isCurrentlySpeaking {
            isCurrentlySpeaking = false
            onSpeakingStateChanged?(false)
        }
    }

    func verifyVoiceSynthesis() -> (voiceName: String, bytes: Int) {
        refreshVoiceStatus()
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("dash_voice_check_\(UUID().uuidString).aiff")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        if let voice = Self.bestAvailableSayVoice(preferred: preferredVoiceName) {
            proc.arguments = ["-v", voice, "-o", tmpURL.path, "Hello, I am Dash."]
        } else {
            proc.arguments = ["-o", tmpURL.path, "Hello, I am Dash."]
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: tmpURL.path),
                  let size = attrs[.size] as? NSNumber else {
                return (activeEnglishVoiceName, 0)
            }
            return (activeEnglishVoiceName, size.intValue)
        } catch {
            return (activeEnglishVoiceName, 0)
        }
    }

    private func drainQueueIfNeeded(session: UInt64) {
        guard session == currentStreamSession else { return }
        guard sayProcess == nil else { return }
        guard !sentenceQueue.isEmpty else {
            if !streamIsOpen {
                markFinishedSpeaking()
            }
            return
        }

        let nextSentence = sentenceQueue.removeFirst()
        launchSayProcess(nextSentence, session: session, allowVoiceFallback: true)
    }

    private func launchSayProcess(_ text: String, session: UInt64, allowVoiceFallback: Bool) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        let chosenVoice = allowVoiceFallback ? Self.bestAvailableSayVoice(preferred: preferredVoiceName) : nil
        if let voice = chosenVoice {
            proc.arguments = ["-v", voice, "-f", "-"]
        } else {
            proc.arguments = ["-f", "-"]
        }

        let inPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        proc.terminationHandler = { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.speechGeneration == session else { return }
                self.sayProcess = nil
                if finished.terminationStatus != 0 && allowVoiceFallback && chosenVoice != nil {
                    self.launchSayProcess(text, session: session, allowVoiceFallback: false)
                    return
                }
                self.drainQueueIfNeeded(session: session)
            }
        }

        do {
            try proc.run()
            sayProcess = proc
            if !isCurrentlySpeaking {
                isCurrentlySpeaking = true
                onSpeakingStateChanged?(true)
            }
            let writeHandle = inPipe.fileHandleForWriting
            let payload = Data(text.utf8)
            DispatchQueue.global(qos: .userInitiated).async {
                try? writeHandle.write(contentsOf: payload)
                try? writeHandle.close()
            }
            armSafetyWatchdog(words: text.split(separator: " ").count, session: session)
        } catch {
            try? inPipe.fileHandleForWriting.close()
            sayProcess = nil
            sentenceQueue.removeAll(keepingCapacity: false)
            streamIsOpen = false
            markFinishedSpeaking()
        }
    }

    private func markFinishedSpeaking() {
        safetyWorkItem?.cancel()
        safetyWorkItem = nil
        activeSpokenLowerText = ""
        if isCurrentlySpeaking {
            isCurrentlySpeaking = false
            onSpeakingStateChanged?(false)
        }
    }

    private func armSafetyWatchdog(words: Int, session: UInt64) {
        safetyWorkItem?.cancel()
        let maxWait = max(12.0, Double(max(1, words)) * 0.85 + 8.0)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.speechGeneration == session else { return }
            self.terminateSayProcessNonBlocking()
            self.sentenceQueue.removeAll(keepingCapacity: false)
            self.streamIsOpen = false
            self.markFinishedSpeaking()
        }
        safetyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + maxWait, execute: work)
    }

    private func terminateSayProcessNonBlocking() {
        guard let proc = sayProcess else { return }
        sayProcess = nil
        guard proc.isRunning else { return }
        proc.terminate()
        DispatchQueue.global(qos: .utility).async {
            let deadline = Date().addingTimeInterval(0.35)
            while proc.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if proc.isRunning {
                Darwin.kill(proc.processIdentifier, SIGKILL)
            }
        }
    }

    static func normalizeSpeechText(_ text: String) -> String {
        var clean = text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+([,.!?])", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "" }
        if let last = clean.last, last.isLetter || last.isNumber {
            clean.append(".")
        }
        return clean
    }
}
