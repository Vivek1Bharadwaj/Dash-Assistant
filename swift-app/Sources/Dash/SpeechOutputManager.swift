import AVFoundation
import Darwin
import Foundation

enum ThinkingCueChoice: Equatable, Sendable {
    case waitLetMeThink
    case hmmWorkingOnIt
    case silence

    var phrase: String? {
        switch self {
        case .waitLetMeThink: return "Wait! Lemme think."
        case .hmmWorkingOnIt: return "Hmm, I'm working on it."
        case .silence: return nil
        }
    }
}

@MainActor
final class SpeechOutputManager: NSObject, AVAudioPlayerDelegate {
    private var sayProcess: Process?
    private var speechGeneration: UInt64 = 0
    private var currentStreamSession: UInt64 = 0
    private var streamIsOpen = false
    private var sentenceQueue: [String] = []
    private var safetyWorkItem: DispatchWorkItem?
    private var isCurrentlySpeaking = false

    private var thinkingPlayer: AVAudioPlayer?
    private var thinkingPhraseCache: [String: Data] = [:]
    private var thinkingCueGeneration: UInt64 = 0
    private var echoGuardReported = false

    var preferredVoiceName: String = "Tara" {
        didSet { refreshVoiceStatus() }
    }

    var onSpeakingStateChanged: ((Bool) -> Void)?
    var onEchoGuardChanged: ((Bool) -> Void)?

    private(set) var activeEnglishVoiceName: String = "Tara"
    private(set) var activeSpokenLowerText: String = ""

    var isSpeaking: Bool {
        isCurrentlySpeaking || (sayProcess?.isRunning == true)
    }

    var isPlayingThinkingCue: Bool {
        thinkingPlayer?.isPlaying == true
    }

    func refreshVoiceStatus() {
        let prev = activeEnglishVoiceName
        if let picked = Self.bestAvailableSayVoice(preferred: preferredVoiceName) {
            activeEnglishVoiceName = picked
        } else {
            activeEnglishVoiceName = "System Default"
        }
        if prev != activeEnglishVoiceName {
            thinkingPhraseCache.removeAll(keepingCapacity: false)
        }
    }

    nonisolated static func bestAvailableSayVoice(preferred: String = "Tara") -> String? {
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
        stopThinkingCue(notifyEcho: false)
        if isCurrentlySpeaking {
            isCurrentlySpeaking = false
            onSpeakingStateChanged?(false)
        }
        notifyEchoGuardIfChanged()
    }

    static func pickThinkingCueChoice(roll: Int? = nil) -> ThinkingCueChoice {
        switch roll ?? Int.random(in: 0..<3) {
        case 0: return .waitLetMeThink
        case 1: return .hmmWorkingOnIt
        default: return .silence
        }
    }

    func prewarmThinkingPhrasesIfNeeded() {
        let voice = activeEnglishVoiceName
        let choices: [ThinkingCueChoice] = [.waitLetMeThink, .hmmWorkingOnIt]
        for choice in choices {
            guard let phrase = choice.phrase else { continue }
            let key = "\(voice)::\(phrase)"
            if thinkingPhraseCache[key] != nil { continue }
            Task { @MainActor [weak self] in
                let data = await Task.detached(priority: .utility) {
                    Self.renderPhraseToAudioData(phrase, preferredVoice: voice)
                }.value
                guard !data.isEmpty else { return }
                self?.thinkingPhraseCache[key] = data
            }
        }
    }

    /// Randomly picks 1 of 3 thinking responses on every user input: "Wait! Lemme think", "Hmm, I'm working on it", or silence.
    @discardableResult
    func maybePlayThinkingCue(forcedChoice: ThinkingCueChoice? = nil) -> ThinkingCueChoice {
        guard !isSpeaking, !isPlayingThinkingCue else { return .silence }
        let choice = forcedChoice ?? Self.pickThinkingCueChoice()
        guard let phrase = choice.phrase else { return .silence }

        thinkingCueGeneration &+= 1
        let gen = thinkingCueGeneration
        let voice = activeEnglishVoiceName
        let key = "\(voice)::\(phrase)"
        if let cached = thinkingPhraseCache[key] {
            playThinkingAudioData(cached)
            return choice
        }

        Task { @MainActor [weak self] in
            let data = await Task.detached(priority: .userInitiated) {
                Self.renderPhraseToAudioData(phrase, preferredVoice: voice)
            }.value
            guard !data.isEmpty, let self else { return }
            self.thinkingPhraseCache[key] = data
            guard self.thinkingCueGeneration == gen, !self.isSpeaking, !self.isPlayingThinkingCue else { return }
            self.playThinkingAudioData(data)
        }
        return choice
    }

    private func playThinkingAudioData(_ data: Data) {
        guard let player = try? AVAudioPlayer(data: data) else { return }
        player.delegate = self
        player.volume = 0.72
        player.prepareToPlay()
        if player.play() {
            thinkingPlayer = player
            notifyEchoGuardIfChanged()
        }
    }

    func stopThinkingCue() {
        stopThinkingCue(notifyEcho: true)
    }

    private func stopThinkingCue(notifyEcho: Bool) {
        thinkingCueGeneration &+= 1
        if let player = thinkingPlayer {
            thinkingPlayer = nil
            if player.isPlaying {
                player.setVolume(0.0, fadeDuration: 0.14)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if player.isPlaying {
                        player.stop()
                    }
                }
            }
        }
        if notifyEcho {
            notifyEchoGuardIfChanged()
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.thinkingPlayer === player {
                self.thinkingPlayer = nil
                self.notifyEchoGuardIfChanged()
            }
        }
    }

    private func notifyEchoGuardIfChanged() {
        let active = isCurrentlySpeaking || isPlayingThinkingCue
        if active != echoGuardReported {
            echoGuardReported = active
            onEchoGuardChanged?(active)
        }
    }

    nonisolated static func renderPhraseToAudioData(_ phrase: String, preferredVoice: String) -> Data {
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("dash_cue_\(UUID().uuidString).aiff")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        if let voice = bestAvailableSayVoice(preferred: preferredVoice) {
            proc.arguments = ["-v", voice, "-o", tmpURL.path, phrase]
        } else {
            proc.arguments = ["-o", tmpURL.path, phrase]
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return Data() }
            return (try? Data(contentsOf: tmpURL)) ?? Data()
        } catch {
            return Data()
        }
    }

    func verifyVoiceSynthesis() -> (voiceName: String, bytes: Int) {
        refreshVoiceStatus()
        let data = Self.renderPhraseToAudioData("Hello, I am Dash.", preferredVoice: preferredVoiceName)
        return (activeEnglishVoiceName, data.count)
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
            stopThinkingCue(notifyEcho: false)
            try proc.run()
            sayProcess = proc
            if !isCurrentlySpeaking {
                isCurrentlySpeaking = true
                onSpeakingStateChanged?(true)
                notifyEchoGuardIfChanged()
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
        notifyEchoGuardIfChanged()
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
            .replacingOccurrences(of: "<(?:tool_call|toolcall)\\b[^>]*>[\\s\\S]*?(?:</(?:tool_call|toolcall)>|$)", with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<function\\s*=[^>]*>[\\s\\S]*?(?:</function>|$)", with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</?(?:tool_call|toolcall|function|parameter)(?:\\b[^>]*)?>?", with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "\\{\\s*\"(?:name|tool_calls?|functionCall)\"[\\s\\S]*$", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+([,.!?])", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "" }
        if let last = clean.last, last.isLetter || last.isNumber {
            clean.append(".")
        }
        return clean
    }

    nonisolated static func popSpeakableClauses(from buffer: inout String, flush: Bool = false) -> [String] {
        if flush {
            let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = ""
            return tail.isEmpty ? [] : [tail]
        }
        var clauses: [String] = []
        while true {
            var splitEnd: String.Index?
            var idx = buffer.startIndex
            while idx < buffer.endIndex {
                let ch = buffer[idx]
                let nextIdx = buffer.index(after: idx)
                let dist = buffer.distance(from: buffer.startIndex, to: idx)
                let atEndOrSpace = nextIdx == buffer.endIndex || buffer[nextIdx].isWhitespace
                if (ch == "." || ch == "!" || ch == "?" || ch == "\n") && atEndOrSpace && dist >= 8 {
                    splitEnd = nextIdx
                    break
                }
                if (ch == "," || ch == ";" || ch == ":") && atEndOrSpace && dist >= 42 {
                    let prefix = buffer[..<nextIdx]
                    if prefix.split(whereSeparator: \.isWhitespace).count >= 6 {
                        splitEnd = nextIdx
                        break
                    }
                }
                idx = nextIdx
            }
            guard let cut = splitEnd else { break }
            let raw = String(buffer[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = String(buffer[cut...]).replacingOccurrences(of: "^[ \\t]+", with: "", options: .regularExpression)
            if !raw.isEmpty {
                clauses.append(raw)
            }
        }
        return clauses
    }
}
