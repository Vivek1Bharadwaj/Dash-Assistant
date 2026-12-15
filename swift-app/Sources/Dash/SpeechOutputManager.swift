import AVFoundation
import Darwin
import Foundation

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
    private var thinkingBuffers: [Data] = []
    private var lastThinkingCueAt: TimeInterval = 0
    private var lastThinkingVariant: Int = -1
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
        stopThinkingCue(notifyEcho: false)
        if isCurrentlySpeaking {
            isCurrentlySpeaking = false
            onSpeakingStateChanged?(false)
        }
        notifyEchoGuardIfChanged()
    }

    /// Plays a gentle, humanized "hmmmm" vocalized hum ~45% of the time when thinking lasts >= 0.65s, staying silent otherwise.
    func maybePlayThinkingCue(forceForTest: Bool = false) {
        guard !isSpeaking, !isPlayingThinkingCue else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !forceForTest {
            guard now - lastThinkingCueAt >= 8.0 else { return }
            guard Double.random(in: 0.0..<1.0) < 0.45 else { return }
        }

        if thinkingBuffers.isEmpty {
            thinkingBuffers = [
                Self.synthesizeThinkingHumWav(variant: 0),
                Self.synthesizeThinkingHumWav(variant: 1),
                Self.synthesizeThinkingHumWav(variant: 2),
            ]
        }
        var nextIdx = Int.random(in: 0..<thinkingBuffers.count)
        if thinkingBuffers.count > 1 && nextIdx == lastThinkingVariant {
            nextIdx = (nextIdx + 1) % thinkingBuffers.count
        }
        lastThinkingVariant = nextIdx
        lastThinkingCueAt = now

        guard let player = try? AVAudioPlayer(data: thinkingBuffers[nextIdx]) else { return }
        player.delegate = self
        player.volume = 0.34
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
        if let player = thinkingPlayer {
            if player.isPlaying {
                player.setVolume(0.0, fadeDuration: 0.08)
                player.stop()
            }
            thinkingPlayer = nil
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

    /// Synthesizes a closed-mouth nasal human "hmmmm" WAV buffer (soft breath onset, vocal-tract formants, natural pitch contour).
    static func synthesizeThinkingHumWav(variant: Int) -> Data {
        let sampleRate = 24000
        let durationSec: Double
        let basePitch: Double
        let pitchRiseHz: Double
        let pitchEndDropHz: Double
        switch variant {
        case 0:
            durationSec = 0.72
            basePitch = 148.0
            pitchRiseHz = 7.0
            pitchEndDropHz = 9.0
        case 1:
            durationSec = 1.08
            basePitch = 136.0
            pitchRiseHz = 5.0
            pitchEndDropHz = 12.0
        default:
            durationSec = 0.88
            basePitch = 142.0
            pitchRiseHz = 10.0
            pitchEndDropHz = 6.0
        }

        let count = Int(Double(sampleRate) * durationSec)
        var pcm = [Int16](repeating: 0, count: count)

        // Formant resonator state for warm closed-lips nasal [m] spectrum (F1 ~ 265 Hz, F2 ~ 960 Hz)
        var y1a = 0.0, y2a = 0.0
        var y1b = 0.0, y2b = 0.0
        var breathLp = 0.0
        var glottalPhase = 0.0
        var seed: UInt64 = UInt64(0x9E37_79B9_7F4A_7C15 &+ UInt64(variant * 7919))

        func nextNoise() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let norm = Double((seed >> 33) & 0xFFFF_FFFF) / Double(UInt32.max)
            return norm * 2.0 - 1.0
        }

        let r1 = exp(-.pi * 65.0 / Double(sampleRate))
        let w1 = 2.0 * .pi * 265.0 / Double(sampleRate)
        let a1 = -2.0 * r1 * cos(w1)
        let a2 = r1 * r1

        let r2 = exp(-.pi * 120.0 / Double(sampleRate))
        let w2 = 2.0 * .pi * 960.0 / Double(sampleRate)
        let b1 = -2.0 * r2 * cos(w2)
        let b2 = r2 * r2

        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            let progress = t / durationSec

            // Natural thinking prosody: gentle rise in first ~35%, calm fall toward tail, soft vibrato
            let arch = progress < 0.35
                ? sin((progress / 0.35) * (.pi * 0.5)) * pitchRiseHz
                : pitchRiseHz - ((progress - 0.35) / 0.65) * (pitchRiseHz + pitchEndDropHz)
            let vibrato = sin(2.0 * .pi * 4.7 * t) * 1.4
            let f0 = max(95.0, basePitch + arch + vibrato)

            glottalPhase += f0 / Double(sampleRate)
            if glottalPhase >= 1.0 { glottalPhase -= 1.0 }

            // Soft glottal pulse harmonics (natural warmth without harsh saw buzz)
            var source = 0.0
            for k in 1...8 {
                let amp = 1.0 / pow(Double(k), 1.35)
                source += amp * sin(2.0 * .pi * Double(k) * glottalPhase)
            }
            source *= 0.42

            // Initial soft aspirated [h] onset over the first ~140ms
            let rawN = nextNoise()
            breathLp = breathLp * 0.82 + rawN * 0.18
            let breathEnv = exp(-t / 0.075) * 0.14

            let res1 = source - a1 * y1a - a2 * y2a
            y2a = y1a
            y1a = res1

            let res2 = source - b1 * y1b - b2 * y2b
            y2b = y1b
            y1b = res2

            // Fade in smoothly (120ms) and taper cleanly (260ms)
            let attack = min(1.0, t / 0.12)
            let release = t > (durationSec - 0.26) ? max(0.0, (durationSec - t) / 0.26) : 1.0
            let env = 0.5 - 0.5 * cos(.pi * min(attack, release))

            let mixed = ((res1 * 0.11 + res2 * 0.03 + source * 0.12) * env) + (breathLp * breathEnv)
            let sample = max(-0.92, min(0.92, tanh(mixed))) * 0.32
            pcm[i] = Int16(sample * Double(Int16.max))
        }

        let dataSize = UInt32(pcm.count * 2)
        var wav = Data(capacity: 44 + Int(dataSize))
        func appendLE32(_ v: UInt32) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 4)) }
        func appendLE16(_ v: UInt16) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 2)) }

        wav.append("RIFF".data(using: .ascii)!)
        appendLE32(36 + dataSize)
        wav.append("WAVE".data(using: .ascii)!)
        wav.append("fmt ".data(using: .ascii)!)
        appendLE32(16)
        appendLE16(1) // PCM
        appendLE16(1) // mono
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * 2))
        appendLE16(2)
        appendLE16(16)
        wav.append("data".data(using: .ascii)!)
        appendLE32(dataSize)
        pcm.withUnsafeBufferPointer { buf in
            wav.append(UnsafeBufferPointer(start: UnsafeRawPointer(buf.baseAddress!).assumingMemoryBound(to: UInt8.self), count: Int(dataSize)))
        }
        return wav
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
