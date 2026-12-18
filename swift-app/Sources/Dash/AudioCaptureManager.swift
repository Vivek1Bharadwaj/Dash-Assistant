import AVFoundation
import CoreML
import Foundation
import SileroVAD
import WhisperKit

struct SpeechCaptureResult: Sendable {
    let text: String
    let speechFrameRatio: Float
    let activeSpeechMs: Int
    let avgLogprob: Float
    let noSpeechProb: Float
}

struct VADAnalysis: Sendable {
    let activeSpeechMs: Int
    let speechFrameRatio: Float
    let maxRms: Float
    let passed: Bool
}

enum AudioCaptureRole: Sendable {
    case idle
    case activeDictation
    case alwaysAlive
}

private actor WhisperWorker {
    private var whisperKit: WhisperKit?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var activeUseGen: UInt64 = 0
    private var lastUsedUptime: TimeInterval = 0
    private var hasLoadedOnce = false

    private let modelCacheRoot: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = support.appendingPathComponent("Dash/WhisperKit", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private func withExclusiveAccess<T>(_ body: () async throws -> T) async rethrows -> T {
        while busy {
            await withCheckedContinuation { cont in
                waiters.append(cont)
            }
        }
        busy = true
        defer {
            busy = false
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.resume()
            }
        }
        return try await body()
    }

    func markActivity() -> UInt64 {
        activeUseGen &+= 1
        lastUsedUptime = ProcessInfo.processInfo.systemUptime
        return activeUseGen
    }

    func ensureLoaded() async throws -> WhisperKit {
        _ = markActivity()
        return try await withExclusiveAccess {
            try await ensureLoadedUnlocked()
        }
    }

    func transcribe(audioArray: [Float], options: DecodingOptions) async throws -> [TranscriptionResult] {
        _ = markActivity()
        return try await withExclusiveAccess {
            let kit = try await ensureLoadedUnlocked()
            let results = try await kit.transcribe(audioArray: audioArray, decodeOptions: options)
            lastUsedUptime = ProcessInfo.processInfo.systemUptime
            return results
        }
    }

    func unloadIfUnused(expectedGen: UInt64) async {
        guard !busy, expectedGen == activeUseGen, whisperKit != nil else { return }
        await withExclusiveAccess {
            guard expectedGen == activeUseGen else { return }
            await whisperKit?.unloadModels()
            whisperKit = nil
        }
    }

    func unloadIfIdle(minIdleSec: TimeInterval) async {
        guard !busy, whisperKit != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastUsedUptime >= minIdleSec else { return }
        let snapGen = activeUseGen
        await withExclusiveAccess {
            guard snapGen == activeUseGen else { return }
            await whisperKit?.unloadModels()
            whisperKit = nil
        }
    }

    func unload() async {
        _ = markActivity()
        await withExclusiveAccess {
            await whisperKit?.unloadModels()
            whisperKit = nil
        }
    }

    private func ensureLoadedUnlocked() async throws -> WhisperKit {
        if let kit = whisperKit, kit.modelState == .loaded {
            return kit
        }
        // Keep Mel/TextDecoder/Prefill on CPU and AudioEncoder on Metal GPU: avoids duplicate decoder Metal buffers (~500-800 MB saved) and ANECompilerService spikes.
        let compute = ModelComputeOptions(
            melCompute: .cpuOnly,
            audioEncoderCompute: .cpuAndGPU,
            textDecoderCompute: .cpuOnly,
            prefillCompute: .cpuOnly
        )
        let modelName = "openai_whisper-large-v3-v20240930_turbo_632MB"
        let cachedModelDir = modelCacheRoot
            .appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(modelName)", isDirectory: true)
        let cachedTokenizerDir = modelCacheRoot
            .appendingPathComponent("models/openai/whisper-large-v3", isDirectory: true)
        let fm = FileManager.default
        let hasEncoder = fm.fileExists(atPath: cachedModelDir.appendingPathComponent("AudioEncoder.mlmodelc").path)
        let hasDecoder = fm.fileExists(atPath: cachedModelDir.appendingPathComponent("TextDecoder.mlmodelc").path)
        let hasMel = fm.fileExists(atPath: cachedModelDir.appendingPathComponent("MelSpectrogram.mlmodelc").path)
        let hasTokenizer = fm.fileExists(atPath: cachedTokenizerDir.appendingPathComponent("tokenizer.json").path)
            || fm.fileExists(atPath: cachedModelDir.appendingPathComponent("tokenizer.json").path)
        let hasLocalModel = hasEncoder && hasDecoder && hasMel && hasTokenizer

        let shouldPrewarmPeakSafe = !hasLoadedOnce
        let config = WhisperKitConfig(
            model: modelName,
            downloadBase: modelCacheRoot,
            modelFolder: hasLocalModel ? cachedModelDir.path : nil,
            tokenizerFolder: modelCacheRoot,
            computeOptions: compute,
            verbose: false,
            logLevel: .error,
            prewarm: shouldPrewarmPeakSafe,
            load: true,
            download: !hasLocalModel
        )
        do {
            let kit = try await WhisperKit(config)
            whisperKit = kit
            hasLoadedOnce = true
            return kit
        } catch {
            whisperKit = nil
            throw error
        }
    }
}

/// Thread-safe DSP and SileroVAD state executed strictly on `vadQueue` or under `bufferLock`.
private final class AudioDSPStorage: @unchecked Sendable {
    struct ChunkAction {
        var readySegment: [Float]?
        var readyVadStats: VADAnalysis?
        var capturedDuringTTS = false
        var notifyListeningState: Bool?
        var levelToPublish: Float?
    }

    let vadQueue = DispatchQueue(label: "com.dash.audio.vad", qos: .userInitiated)
    let bufferLock = NSLock()

    var dictationSamples: [Float] = []
    var role: AudioCaptureRole = .idle
    var alwaysAlivePaused = false
    var assistantIsSpeaking = false
    var lastSpeakingEndedAt: TimeInterval = 0
    var assistantSilenceCutoffSec: TimeInterval = 1.05
    var vadSpeechProbThreshold: Float = 0.45
    var vadMinSpeechMs: Int = 180

    private var liveVad: SileroVAD?
    private var batchVad: SileroVAD?
    private var vadInitAttempted = false
    private var lastLevelEmittedAt: TimeInterval = 0
    private var assistantPreRoll: [Float] = []
    private var assistantNoiseFloor: Float = 0.003
    private var assistantSpeechStarted = false
    private var assistantSpeechFrames = 0
    private var assistantVadSpeechChunks = 0
    private var assistantVadTotalChunks = 0
    private var assistantVadMaxRms: Float = 0
    private var assistantSpeechSamples: [Float] = []
    private var assistantSilenceDuration: TimeInterval = 0
    private var liveVadRemainder: [Float] = []
    private var ttsRollingSamples: [Float] = []
    private var ttsSamplesSinceCheck: Int = 0
    private var ttsPeakRmsSinceCheck: Float = 0
    private var ttsVadTriggeredSinceCheck = false

    func ensureVADLoadedOnQueue(log: (String) -> Void) -> Bool {
        if liveVad != nil && batchVad != nil {
            return true
        }
        guard !vadInitAttempted else {
            return liveVad != nil
        }
        vadInitAttempted = true
        do {
            liveVad = try SileroVAD()
            batchVad = try SileroVAD()
            log("SileroVAD CoreML loaded (chunk=\(SileroVAD.chunkSize))")
            return true
        } catch {
            log("SileroVAD unavailable, using adaptive RMS fallback: \(error.localizedDescription)")
            return false
        }
    }

    private func finalizeSegmentOnQueue(_ action: inout ChunkAction) {
        let total = max(1, assistantVadTotalChunks)
        let minFrames = max(2, Int(ceil(Double(vadMinSpeechMs) / 36.0)))
        action.readyVadStats = VADAnalysis(
            activeSpeechMs: assistantVadSpeechChunks * 36,
            speechFrameRatio: Float(assistantVadSpeechChunks) / Float(total),
            maxRms: assistantVadMaxRms,
            passed: assistantVadSpeechChunks >= minFrames && assistantVadMaxRms >= 0.0018
        )
        action.readySegment = assistantSpeechSamples
        resetAssistantBuffersLocked()
        action.notifyListeningState = false
        action.levelToPublish = 0.0
    }

    func resetAssistantBuffersLocked() {
        assistantPreRoll.removeAll(keepingCapacity: true)
        assistantSpeechStarted = false
        assistantSpeechFrames = 0
        assistantVadSpeechChunks = 0
        assistantVadTotalChunks = 0
        assistantVadMaxRms = 0
        assistantSpeechSamples.removeAll(keepingCapacity: true)
        assistantSilenceDuration = 0
        liveVadRemainder.removeAll(keepingCapacity: true)
        ttsRollingSamples.removeAll(keepingCapacity: true)
        ttsSamplesSinceCheck = 0
        ttsPeakRmsSinceCheck = 0
        ttsVadTriggeredSinceCheck = false
        liveVad?.reset()
    }

    func beginDictationBuffersLocked() {
        dictationSamples.removeAll(keepingCapacity: true)
        if role == .alwaysAlive && !assistantPreRoll.isEmpty {
            dictationSamples.append(contentsOf: assistantPreRoll.suffix(4800))
        }
        resetAssistantBuffersLocked()
    }

    func takeDictationSamplesLocked() -> [Float] {
        let s = dictationSamples
        dictationSamples.removeAll(keepingCapacity: false)
        resetAssistantBuffersLocked()
        return s
    }

    func analyzeSpeechWithVADOnQueue(_ samples: [Float], log: (String) -> Void) -> VADAnalysis {
        let (probThreshold, minSpeechMs, noiseFloor) = bufferLock.withLock {
            (vadSpeechProbThreshold, vadMinSpeechMs, assistantNoiseFloor)
        }
        let minFrames = max(2, Int(ceil(Double(minSpeechMs) / 36.0)))
        var maxRms: Float = 0
        var offset = 0
        var totalChunks = 0
        var speechChunks = 0

        let hasVad = ensureVADLoadedOnQueue(log: log)
        batchVad?.reset()

        while offset + SileroVAD.chunkSize <= samples.count {
            let chunk = Array(samples[offset..<(offset + SileroVAD.chunkSize)])
            offset += SileroVAD.chunkSize
            totalChunks += 1

            var sumSq: Float = 0
            for s in chunk { sumSq += s * s }
            let rms = sqrt(sumSq / Float(chunk.count))
            if rms > maxRms { maxRms = rms }

            if hasVad, let vad = batchVad, let prob = try? vad.process(chunk) {
                if prob >= probThreshold && rms >= 0.0018 {
                    speechChunks += 1
                }
            } else if rms >= max(0.006, noiseFloor * 2.0) {
                speechChunks += 1
            }
        }

        let activeMs = speechChunks * 36
        let ratio = totalChunks > 0 ? Float(speechChunks) / Float(totalChunks) : 0.0
        let passed = speechChunks >= minFrames && maxRms >= 0.0018
        return VADAnalysis(activeSpeechMs: activeMs, speechFrameRatio: ratio, maxRms: maxRms, passed: passed)
    }

    func processChunkOnQueue(_ mono16k: [Float], rms: Float, log: (String) -> Void) -> ChunkAction {
        var action = ChunkAction()
        let (currentRole, isPaused, probThreshold, silenceCutoff) = bufferLock.withLock {
            (role, alwaysAlivePaused, vadSpeechProbThreshold, assistantSilenceCutoffSec)
        }

        switch currentRole {
        case .idle:
            return action
        case .activeDictation:
            let now = ProcessInfo.processInfo.systemUptime
            let shouldEmit = bufferLock.withLock { () -> Bool in
                dictationSamples.append(contentsOf: mono16k)
                if now - lastLevelEmittedAt >= 0.04 {
                    lastLevelEmittedAt = now
                    return true
                }
                return false
            }
            if shouldEmit {
                action.levelToPublish = min(1.0, rms * 20.0)
            }
            return action
        case .alwaysAlive:
            guard !isPaused else { return action }
            _ = ensureVADLoadedOnQueue(log: log)

            bufferLock.lock()
            let duringTTS = assistantIsSpeaking
            let inEchoTail = !duringTTS && (ProcessInfo.processInfo.systemUptime - lastSpeakingEndedAt) < 0.65

            if inEchoTail {
                if assistantSpeechStarted {
                    action.notifyListeningState = false
                    action.levelToPublish = 0.0
                }
                resetAssistantBuffersLocked()
            } else {
                liveVadRemainder.append(contentsOf: mono16k)
                if liveVadRemainder.count > 16000 {
                    liveVadRemainder.removeFirst(liveVadRemainder.count - 16000)
                }

                while liveVadRemainder.count >= SileroVAD.chunkSize && action.readySegment == nil {
                    let frame = Array(liveVadRemainder.prefix(SileroVAD.chunkSize))
                    liveVadRemainder.removeFirst(SileroVAD.chunkSize)
                    let frameDuration = Double(SileroVAD.chunkSize) / 16000.0
                    var sumSq: Float = 0
                    for s in frame { sumSq += s * s }
                    let frameRms = sqrt(sumSq / Float(frame.count))

                    let softRmsGate = max(0.0022, min(0.008, assistantNoiseFloor * 1.4))
                    let loudRmsGate = max(0.018, assistantNoiseFloor * 2.8)
                    // Skip CoreML SileroVAD during quiet silence when not speaking; pre-roll still keeps the last 0.6s for word onsets.
                    let shouldRunVad = duringTTS || assistantSpeechStarted || frameRms >= softRmsGate * 0.72
                    let vadProb: Float? = if shouldRunVad, let vad = liveVad { try? vad.process(frame) } else { nil }
                    let frameHasSpeech: Bool
                    if let vadProb {
                        frameHasSpeech = (vadProb >= probThreshold && frameRms >= softRmsGate) || frameRms >= loudRmsGate
                    } else if shouldRunVad {
                        frameHasSpeech = frameRms >= max(0.009, assistantNoiseFloor * 2.2)
                    } else {
                        frameHasSpeech = false
                    }

                    if duringTTS {
                        if assistantSpeechStarted {
                            action.notifyListeningState = false
                            action.levelToPublish = 0.0
                        }
                        assistantSpeechStarted = false
                        assistantSpeechFrames = 0
                        assistantSilenceDuration = 0
                        assistantPreRoll.removeAll(keepingCapacity: true)
                        assistantSpeechSamples.removeAll(keepingCapacity: true)

                        ttsRollingSamples.append(contentsOf: frame)
                        if ttsRollingSamples.count > 24000 {
                            ttsRollingSamples.removeFirst(ttsRollingSamples.count - 24000)
                        }
                        ttsSamplesSinceCheck += frame.count
                        if frameRms > ttsPeakRmsSinceCheck {
                            ttsPeakRmsSinceCheck = frameRms
                        }
                        if frameHasSpeech || (vadProb ?? 0) >= 0.42 {
                            ttsVadTriggeredSinceCheck = true
                        }

                        let ttsSpeechGate = max(0.014, min(0.032, assistantNoiseFloor * 2.2))
                        if ttsRollingSamples.count >= 6400
                            && ttsSamplesSinceCheck >= 7200
                            && (ttsVadTriggeredSinceCheck || ttsPeakRmsSinceCheck >= ttsSpeechGate) {
                            action.readySegment = ttsRollingSamples
                            action.capturedDuringTTS = true
                            ttsSamplesSinceCheck = 0
                            ttsPeakRmsSinceCheck = 0
                            ttsVadTriggeredSinceCheck = false
                        }
                    } else {
                        ttsRollingSamples.removeAll(keepingCapacity: true)
                        ttsSamplesSinceCheck = 0
                        ttsPeakRmsSinceCheck = 0
                        ttsVadTriggeredSinceCheck = false

                        if !assistantSpeechStarted {
                            assistantPreRoll.append(contentsOf: frame)
                            if assistantPreRoll.count > 9600 {
                                assistantPreRoll.removeFirst(assistantPreRoll.count - 9600)
                            }
                        }

                        let maxBufferSamples = 16000 * 18
                        if frameHasSpeech {
                            assistantSpeechFrames += 1
                            if !assistantSpeechStarted && assistantSpeechFrames >= 2 {
                                assistantSpeechStarted = true
                                assistantSpeechSamples = assistantPreRoll
                                assistantPreRoll.removeAll(keepingCapacity: true)
                                action.notifyListeningState = true
                            }
                            if assistantSpeechStarted {
                                assistantSilenceDuration = 0
                                assistantSpeechSamples.append(contentsOf: frame)
                                assistantVadTotalChunks += 1
                                if frameHasSpeech { assistantVadSpeechChunks += 1 }
                                if frameRms > assistantVadMaxRms { assistantVadMaxRms = frameRms }
                                action.levelToPublish = min(1.0, frameRms * 20.0)
                                if assistantSpeechSamples.count >= maxBufferSamples {
                                    finalizeSegmentOnQueue(&action)
                                }
                            }
                        } else if assistantSpeechStarted {
                            assistantSilenceDuration += frameDuration
                            assistantSpeechSamples.append(contentsOf: frame)
                            assistantVadTotalChunks += 1
                            if frameHasSpeech { assistantVadSpeechChunks += 1 }
                            if frameRms > assistantVadMaxRms { assistantVadMaxRms = frameRms }
                            action.levelToPublish = min(1.0, frameRms * 20.0)
                            if assistantSilenceDuration >= silenceCutoff {
                                finalizeSegmentOnQueue(&action)
                            }
                        } else {
                            assistantSpeechFrames = 0
                            assistantNoiseFloor = min(0.020, max(0.002, assistantNoiseFloor * 0.95 + frameRms * 0.05))
                        }
                    }
                }
            }
            if let lvl = action.levelToPublish, lvl > 0.0 {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastLevelEmittedAt < 0.04 {
                    action.levelToPublish = nil
                } else {
                    lastLevelEmittedAt = now
                }
            }
            bufferLock.unlock()
            return action
        }
    }
}

@MainActor
final class AudioCaptureManager {
    private var audioEngine: AVAudioEngine?
    private var audioConfigObserver: NSObjectProtocol?
    private let dsp = AudioDSPStorage()
    private let whisperWorker = WhisperWorker()
    private var idleUnloadTask: Task<Void, Never>?
    private var dictationEpoch: UInt64 = 0

    private var alwaysAliveEnabled = true
    private var utteranceHandler: ((String) -> Void)?
    private var assistantTranscribeTask: Task<Void, Never>?
    private var pendingInterruptSegment: [Float]?

    var activeSpokenTextProvider: (() -> String)?
    var onAudioLevel: ((Float) -> Void)?
    var onAssistantUserSpeakingChanged: ((Bool) -> Void)?
    var onAssistantSpeechCommitted: (() -> Void)?
    var onWakeInterruptDetected: ((String) -> Void)?
    var onAssistantUtteranceDiscarded: (() -> Void)?
    var onDebugLog: ((String) -> Void)?

    var assistantSilenceCutoffSec: TimeInterval {
        dsp.bufferLock.withLock { dsp.assistantSilenceCutoffSec }
    }

    func configureVAD(silenceCutoffSec: Double?, speechProbThreshold: Float?, minSpeechMs: Int?) {
        dsp.bufferLock.withLock {
            if let cutoff = silenceCutoffSec {
                dsp.assistantSilenceCutoffSec = min(1.2, max(0.9, cutoff))
            }
            if let threshold = speechProbThreshold {
                dsp.vadSpeechProbThreshold = min(0.85, max(0.20, threshold))
            }
            if let minMs = minSpeechMs {
                dsp.vadMinSpeechMs = max(72, min(500, minMs))
            }
        }
    }

    @discardableResult
    func ensureVADLoaded() -> Bool {
        dsp.vadQueue.sync {
            dsp.ensureVADLoadedOnQueue { [weak self] msg in
                DispatchQueue.main.async { self?.onDebugLog?(msg) }
            }
        }
    }

    private func analyzeSpeechWithVADAsync(_ samples: [Float]) async -> VADAnalysis {
        let box = dsp
        return await withCheckedContinuation { cont in
            box.vadQueue.async { [weak self] in
                let result = box.analyzeSpeechWithVADOnQueue(samples) { msg in
                    DispatchQueue.main.async { self?.onDebugLog?(msg) }
                }
                cont.resume(returning: result)
            }
        }
    }

    func ensureModelLoaded() async throws {
        idleUnloadTask?.cancel()
        _ = try await whisperWorker.ensureLoaded()
        scheduleIdleUnload()
    }

    func unloadWhisperIfIdle(minIdleSec: TimeInterval = 20.0) async {
        let activeRole = dsp.bufferLock.withLock { dsp.role }
        guard activeRole != .activeDictation, assistantTranscribeTask == nil else { return }
        await whisperWorker.unloadIfIdle(minIdleSec: minIdleSec)
    }

    // MARK: - Right-Option Dictation Mode

    func startDictationCapture() async throws {
        dictationEpoch &+= 1
        let startEpoch = dictationEpoch

        let granted = await requestMicPermissionIfNeeded()
        guard dictationEpoch == startEpoch else { return }
        guard granted else {
            throw NSError(
                domain: "DashAudio",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: "Microphone access denied. Enable Dash in System Settings → Privacy & Security → Microphone."]
            )
        }

        idleUnloadTask?.cancel()
        let worker = whisperWorker
        Task.detached(priority: .userInitiated) {
            _ = try? await worker.ensureLoaded()
        }

        dsp.bufferLock.withLock {
            dsp.beginDictationBuffersLocked()
            dsp.role = .activeDictation
        }
        pendingInterruptSegment = nil

        if audioEngine == nil {
            try startEngine()
        }
    }

    func cancelDictationCapture() {
        dictationEpoch &+= 1
        let isPaused = dsp.bufferLock.withLock { () -> Bool in
            dsp.dictationSamples.removeAll(keepingCapacity: false)
            dsp.resetAssistantBuffersLocked()
            dsp.role = alwaysAliveEnabled ? .alwaysAlive : .idle
            return dsp.alwaysAlivePaused
        }
        onAudioLevel?(0.0)
        if alwaysAliveEnabled {
            if !isPaused {
                ensureAlwaysAliveRunning()
            }
        } else {
            stopEngine()
        }
    }

    func debugRecordedSampleCount() -> Int {
        dsp.bufferLock.withLock { dsp.dictationSamples.count }
    }

    func stopDictationAndTranscribe() async throws -> SpeechCaptureResult? {
        dictationEpoch &+= 1
        onAudioLevel?(0.0)
        let (samples, isPaused) = dsp.bufferLock.withLock { () -> ([Float], Bool) in
            let s = dsp.takeDictationSamplesLocked()
            dsp.role = alwaysAliveEnabled ? .alwaysAlive : .idle
            return (s, dsp.alwaysAlivePaused)
        }

        if alwaysAliveEnabled {
            if !isPaused {
                ensureAlwaysAliveRunning()
            }
        } else {
            stopEngine()
        }
        scheduleIdleUnload()

        guard samples.count >= SileroVAD.chunkSize * 5 else {
            return nil
        }

        let vadAnalysis = await analyzeSpeechWithVADAsync(samples)
        guard vadAnalysis.passed else {
            onDebugLog?(
                "Dictation dropped by Stage-1 VAD (speechMs=\(vadAnalysis.activeSpeechMs), ratio=\(String(format: "%.2f", vadAnalysis.speechFrameRatio)), maxRms=\(String(format: "%.4f", vadAnalysis.maxRms)))"
            )
            return nil
        }

        let decode = try await transcribeEnglishDetailed(samples)
        guard let filteredText = Self.filterSpeechResult(
            decode.text,
            speechFrameRatio: vadAnalysis.speechFrameRatio,
            activeSpeechMs: vadAnalysis.activeSpeechMs,
            avgLogprob: decode.avgLogprob,
            noSpeechProb: decode.noSpeechProb,
            forDictation: true
        ) else {
            onDebugLog?(
                "Dictation dropped by Stage-2/3 filter (raw=\"\(decode.text)\", speechMs=\(vadAnalysis.activeSpeechMs), ratio=\(String(format: "%.2f", vadAnalysis.speechFrameRatio)), logprob=\(String(format: "%.2f", decode.avgLogprob)))"
            )
            return nil
        }

        return SpeechCaptureResult(
            text: filteredText,
            speechFrameRatio: vadAnalysis.speechFrameRatio,
            activeSpeechMs: vadAnalysis.activeSpeechMs,
            avgLogprob: decode.avgLogprob,
            noSpeechProb: decode.noSpeechProb
        )
    }

    // MARK: - Always-Alive Hands-Free Assistant Mode

    func startAlwaysAliveLoop(onUtterance: @escaping (String) -> Void) {
        let wasAlreadyRunning = alwaysAliveEnabled && utteranceHandler != nil
        alwaysAliveEnabled = true
        utteranceHandler = onUtterance
        let (isPaused, role) = dsp.bufferLock.withLock { () -> (Bool, AudioCaptureRole) in
            if !wasAlreadyRunning && dsp.role != .activeDictation {
                dsp.alwaysAlivePaused = false
                dsp.role = .alwaysAlive
            }
            return (dsp.alwaysAlivePaused, dsp.role)
        }
        // Keep only lightweight SileroVAD (~35 MB) resident during silence; WhisperKit (~1.8 GB) loads when speech starts.
        let box = dsp
        box.vadQueue.async { [weak self] in
            _ = box.ensureVADLoadedOnQueue { msg in
                DispatchQueue.main.async { self?.onDebugLog?(msg) }
            }
        }
        if !isPaused && role != .activeDictation {
            ensureAlwaysAliveRunning()
        }
    }

    func stopAlwaysAliveLoop() {
        alwaysAliveEnabled = false
        utteranceHandler = nil
        assistantTranscribeTask?.cancel()
        assistantTranscribeTask = nil
        pendingInterruptSegment = nil
        let shouldStop = dsp.bufferLock.withLock { () -> Bool in
            dsp.alwaysAlivePaused = false
            dsp.resetAssistantBuffersLocked()
            return dsp.role == .alwaysAlive
        }
        if shouldStop {
            stopEngine()
        }
        Task { @MainActor [weak self] in
            await self?.unloadWhisperIfIdle(minIdleSec: 0)
        }
    }

    func setAssistantPaused(_ paused: Bool) {
        let (changed, role) = dsp.bufferLock.withLock { () -> (Bool, AudioCaptureRole) in
            guard dsp.alwaysAlivePaused != paused else { return (false, dsp.role) }
            dsp.alwaysAlivePaused = paused
            dsp.resetAssistantBuffersLocked()
            if !paused && alwaysAliveEnabled && dsp.role != .activeDictation {
                dsp.role = .alwaysAlive
            }
            return (true, dsp.role)
        }
        guard changed else { return }
        if paused {
            pendingInterruptSegment = nil
        } else if alwaysAliveEnabled && role != .activeDictation {
            ensureAlwaysAliveRunning()
        }
        onDebugLog?("AlwaysAlive paused=\(paused)")
    }

    func setAssistantSpeaking(_ speaking: Bool) {
        let role = dsp.bufferLock.withLock { () -> AudioCaptureRole in
            dsp.assistantIsSpeaking = speaking
            if !speaking {
                dsp.lastSpeakingEndedAt = ProcessInfo.processInfo.systemUptime
            }
            dsp.resetAssistantBuffersLocked()
            if speaking && alwaysAliveEnabled && dsp.role != .activeDictation {
                dsp.alwaysAlivePaused = false
                dsp.role = .alwaysAlive
            }
            return dsp.role
        }
        if !speaking {
            pendingInterruptSegment = nil
        }
        if speaking && alwaysAliveEnabled && role != .activeDictation {
            ensureAlwaysAliveRunning()
        }
    }

    private func ensureAlwaysAliveRunning() {
        let canStart = dsp.bufferLock.withLock { !dsp.alwaysAlivePaused && dsp.role != .activeDictation }
        guard alwaysAliveEnabled, canStart else { return }
        if audioEngine != nil {
            dsp.bufferLock.withLock { dsp.role = .alwaysAlive }
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.alwaysAliveEnabled, self.audioEngine == nil else { return }
            let stillCan = self.dsp.bufferLock.withLock { !self.dsp.alwaysAlivePaused && self.dsp.role != .activeDictation }
            guard stillCan else { return }
            let granted = await self.requestMicPermissionIfNeeded()
            guard granted else {
                self.onDebugLog?("AlwaysAlive mic permission denied")
                return
            }
            let readyToRun = self.dsp.bufferLock.withLock { () -> Bool in
                guard self.alwaysAliveEnabled, !self.dsp.alwaysAlivePaused, self.dsp.role != .activeDictation, self.audioEngine == nil else {
                    return false
                }
                self.dsp.role = .alwaysAlive
                return true
            }
            guard readyToRun else { return }
            do {
                try self.startEngine()
                self.onDebugLog?("AlwaysAlive mic engine started")
            } catch {
                self.onDebugLog?("AlwaysAlive mic start error: \(error.localizedDescription)")
            }
        }
    }

    private func startAssistantTranscribeTask(_ segment: [Float], capturedDuringTTS: Bool, precomputedVAD: VADAnalysis? = nil) {
        assistantTranscribeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.assistantTranscribeTask = nil
                let (paused, speaking) = self.dsp.bufferLock.withLock { (self.dsp.alwaysAlivePaused, self.dsp.assistantIsSpeaking) }
                if !paused, speaking, let queued = self.pendingInterruptSegment {
                    self.pendingInterruptSegment = nil
                    self.startAssistantTranscribeTask(queued, capturedDuringTTS: true)
                }
            }
            do {
                let vadAnalysis = if let precomputed = precomputedVAD {
                    precomputed
                } else {
                    await self.analyzeSpeechWithVADAsync(segment)
                }
                if !vadAnalysis.passed {
                    if !capturedDuringTTS {
                        self.onAssistantUtteranceDiscarded?()
                    }
                    return
                }
                let decode = try await self.transcribeEnglishDetailed(segment)
                let pausedNow = self.dsp.bufferLock.withLock { self.dsp.alwaysAlivePaused }
                guard !pausedNow else { return }
                guard let cleaned = Self.filterSpeechResult(
                    decode.text,
                    speechFrameRatio: vadAnalysis.speechFrameRatio,
                    activeSpeechMs: vadAnalysis.activeSpeechMs,
                    avgLogprob: decode.avgLogprob,
                    noSpeechProb: decode.noSpeechProb,
                    forDictation: false
                ) else {
                    if !capturedDuringTTS {
                        self.onAssistantUtteranceDiscarded?()
                    }
                    return
                }
                if capturedDuringTTS {
                    let spokenLower = self.activeSpokenTextProvider?() ?? ""
                    if Self.isLikelyAssistantEcho(cleaned, activeSpokenLowerText: spokenLower) {
                        return
                    }
                    guard Self.containsInterruptWakeWord(cleaned) else {
                        return
                    }
                    self.pendingInterruptSegment = nil
                    self.onDebugLog?("Wake interrupt heard while speaking: \(cleaned)")
                    self.onWakeInterruptDetected?(cleaned)
                    return
                }
                let speakingNow = self.dsp.bufferLock.withLock { self.dsp.assistantIsSpeaking }
                guard !speakingNow else { return }
                self.onDebugLog?("AlwaysAlive heard: \(cleaned)")
                self.utteranceHandler?(cleaned)
            } catch {
                self.onDebugLog?("AlwaysAlive transcribe error: \(error.localizedDescription)")
            }
        }
    }

    static func isLikelyAssistantEcho(_ transcript: String, activeSpokenLowerText: String) -> Bool {
        let cleanSpoken = activeSpokenLowerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSpoken.isEmpty else { return false }
        let normWords: (String) -> [String] = { text in
            text.lowercased()
                .replacingOccurrences(of: "[^a-z0-9\\s]", with: " ", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
        }
        let heardWords = normWords(transcript)
        guard !heardWords.isEmpty else { return false }
        let spokenList = normWords(cleanSpoken)
        let spokenWords = Set(spokenList)
        guard !spokenWords.isEmpty else { return false }
        let phrase = heardWords.joined(separator: " ")
        let spokenJoined = spokenList.joined(separator: " ")
        if spokenJoined.contains(phrase) && heardWords.count <= 6 {
            return true
        }
        let matches = heardWords.filter { spokenWords.contains($0) }.count
        return Double(matches) / Double(heardWords.count) >= 0.7 && heardWords.count >= 2
    }

    static func containsInterruptWakeWord(_ text: String) -> Bool {
        let pattern = "(?i)\\b(?:hello|helo|heya|hey|hi|listen|dash|diya|siya|sia|sayya|saya|seeya|ziya|zia|cia|stop|wait)\\b|\\b(?:see\\s+ya|just\\s+listen|hold\\s+on|excuse\\s+me)\\b"
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    static func defaultDecodingOptions() -> DecodingOptions {
        DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: "en",
            temperature: 0.0,
            temperatureFallbackCount: 1,
            usePrefillPrompt: true,
            usePrefillCache: true,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            windowClipTime: 0.0,
            suppressBlank: true,
            logProbThreshold: -1.0,
            noSpeechThreshold: 0.65,
            concurrentWorkerCount: 2
        )
    }

    private func transcribeEnglishDetailed(_ samples: [Float]) async throws -> (text: String, avgLogprob: Float, noSpeechProb: Float) {
        let options = Self.defaultDecodingOptions()
        let results = try await whisperWorker.transcribe(audioArray: samples, options: options)
        scheduleIdleUnload()
        let segments = results.flatMap(\.segments)
        let keptSegments = segments.filter { $0.noSpeechProb <= 0.65 }

        let joined: String
        let avgLogprob: Float
        let maxNoSpeech: Float
        if !segments.isEmpty {
            if keptSegments.isEmpty {
                return ("", -2.0, segments.map(\.noSpeechProb).max() ?? 1.0)
            }
            joined = keptSegments.map(\.text).joined(separator: " ")
            avgLogprob = keptSegments.map(\.avgLogprob).reduce(0, +) / Float(keptSegments.count)
            maxNoSpeech = keptSegments.map(\.noSpeechProb).max() ?? 0.0
        } else {
            joined = results.map(\.text).joined(separator: " ")
            avgLogprob = 0.0
            maxNoSpeech = 0.0
        }

        let cleaned = joined
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned, avgLogprob, maxNoSpeech)
    }

    static func stripWhisperTags(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        if let regex = try? NSRegularExpression(pattern: "\\[[^\\]]+\\]|\\([^\\)]+\\)|\\*[^\\*]+\\*") {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(location: 0, length: (text as NSString).length),
                withTemplate: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func filterSpeechResult(
        _ raw: String,
        speechFrameRatio: Float,
        activeSpeechMs: Int,
        avgLogprob: Float,
        noSpeechProb: Float,
        forDictation: Bool
    ) -> String? {
        let baseCleaned = forDictation ? sanitizeDictationTranscript(raw) : stripWhisperTags(raw)
        guard var text = baseCleaned else { return nil }
        if !forDictation {
            text = text.replacingOccurrences(of: "^[-–—•\\s]+", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2 else { return nil }
        }

        let norm = text.lowercased()
            .replacingOccurrences(of: "[^a-z\\s]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !norm.isEmpty else { return nil }

        let alwaysDropHallucinations: Set<String> = [
            "you", "thanks for watching", "thank you for watching",
            "thanks for listening", "subtitles by", "amara org", "uh", "um"
        ]
        if alwaysDropHallucinations.contains(norm) {
            return nil
        }

        let contextHallucinations: Set<String> = [
            "thank you", "thanks", "thank you very much", "bye", "bye bye", "hmm", "oh"
        ]
        let borderline = speechFrameRatio < 0.25 || activeSpeechMs < 350 || avgLogprob < -0.75 || noSpeechProb > 0.50
        if contextHallucinations.contains(norm) && borderline {
            return nil
        }
        if !forDictation {
            let blips: Set<String> = ["hmm", "uh", "um", "oh", "bye"]
            if blips.contains(norm) {
                return nil
            }
        }
        return text
    }

    static func sanitizeDictationTranscript(_ raw: String) -> String? {
        let cleaned = stripWhisperTags(raw)
        let hasAlnum = cleaned.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        return hasAlnum ? cleaned : nil
    }

    static func sanitizeAssistantUtterance(_ raw: String) -> String? {
        var text = stripWhisperTags(raw)
        guard !text.isEmpty else { return nil }
        text = text.replacingOccurrences(of: "^[-–—•\\s]+", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2 else { return nil }

        let strippedPunct = text.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        guard strippedPunct.count >= 2 else { return nil }

        let lower = strippedPunct.lowercased()
        let ignoredBlips: Set<String> = ["you", "thank you", "thanks", "bye", "hmm", "uh", "um", "oh"]
        if ignoredBlips.contains(lower) {
            return nil
        }
        return text
    }

    // MARK: - Single Persistent Reliable AVAudioEngine (16 kHz Mono Float32)

    private func startEngine() throws {
        stopAudioGraphOnly()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            throw NSError(
                domain: "DashAudio",
                code: 503,
                userInfo: [NSLocalizedDescriptionKey: "No active audio input device or microphone format available."]
            )
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "DashAudio", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to create 16kHz mono PCM format"])
        }

        var monoInputFormat: AVAudioFormat?
        var converter: AVAudioConverter?
        var cachedMonoBuf: AVAudioPCMBuffer?
        var cachedOutBuf: AVAudioPCMBuffer?
        let box = dsp

        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
            let frames = buffer.frameLength
            let srcRate = buffer.format.sampleRate
            guard frames > 0, srcRate > 0, buffer.format.commonFormat == .pcmFormatFloat32 else { return }

            if monoInputFormat == nil || monoInputFormat?.sampleRate != srcRate {
                monoInputFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: srcRate,
                    channels: 1,
                    interleaved: false
                )
                if let monoFmt = monoInputFormat {
                    converter = AVAudioConverter(from: monoFmt, to: targetFormat)
                }
                cachedMonoBuf = nil
            }

            guard let monoFmt = monoInputFormat, let conv = converter else { return }
            if cachedMonoBuf == nil || cachedMonoBuf!.frameCapacity < frames {
                cachedMonoBuf = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: frames)
            }
            guard let monoBuf = cachedMonoBuf, let dst = monoBuf.floatChannelData?[0] else {
                return
            }
            monoBuf.frameLength = frames

            if buffer.format.isInterleaved {
                let channels = max(1, Int(buffer.format.channelCount))
                guard let inPtr = buffer.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else { return }
                for i in 0..<Int(frames) {
                    dst[i] = inPtr[i * channels]
                }
            } else if let inChannels = buffer.floatChannelData {
                dst.update(from: inChannels[0], count: Int(frames))
            } else {
                return
            }

            let ratio = 16000.0 / max(srcRate, 1.0)
            let outCap = AVAudioFrameCount(max(64, ceil(Double(frames) * ratio) + 16))
            if cachedOutBuf == nil || cachedOutBuf!.frameCapacity < outCap {
                cachedOutBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap)
            }
            guard let outBuffer = cachedOutBuf else { return }

            var convError: NSError?
            var used = false
            conv.convert(to: outBuffer, error: &convError) { _, outStatus in
                if used {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                used = true
                outStatus.pointee = .haveData
                return monoBuf
            }

            guard convError == nil, let outPtr = outBuffer.floatChannelData?[0] else { return }
            let count = Int(outBuffer.frameLength)
            guard count > 0 else { return }

            let samples = Array(UnsafeBufferPointer(start: outPtr, count: count))
            var sumSq: Float = 0
            for s in samples { sumSq += s * s }
            let rms = sqrt(sumSq / Float(count))

            box.vadQueue.async {
                let action = box.processChunkOnQueue(samples, rms: rms) { msg in
                    DispatchQueue.main.async { [weak self] in self?.onDebugLog?(msg) }
                }
                if action.notifyListeningState != nil || action.levelToPublish != nil || action.readySegment != nil {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if let speaking = action.notifyListeningState {
                            self.onAssistantUserSpeakingChanged?(speaking)
                            if speaking {
                                let worker = self.whisperWorker
                                Task.detached(priority: .userInitiated) {
                                    _ = try? await worker.ensureLoaded()
                                }
                            }
                        }
                        if let lvl = action.levelToPublish {
                            self.onAudioLevel?(lvl)
                        }
                        if let segment = action.readySegment, segment.count >= 3200 {
                            let paused = self.dsp.bufferLock.withLock { self.dsp.alwaysAlivePaused }
                            guard !paused else { return }
                            if self.assistantTranscribeTask != nil {
                                if action.capturedDuringTTS {
                                    self.pendingInterruptSegment = segment
                                }
                                return
                            }
                            if !action.capturedDuringTTS {
                                self.onAssistantSpeechCommitted?()
                            }
                            self.startAssistantTranscribeTask(segment, capturedDuringTTS: action.capturedDuringTTS, precomputedVAD: action.readyVadStats)
                        }
                    }
                }
            }
        }

        engine.prepare()
        try engine.start()
        audioEngine = engine
        audioConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.audioEngine === engine else { return }
                let (activeRole, paused) = self.dsp.bufferLock.withLock { (self.dsp.role, self.dsp.alwaysAlivePaused) }
                self.onDebugLog?("Audio hardware configuration changed; recovering safely")
                self.stopAudioGraphOnly()
                if activeRole == .activeDictation {
                    try? self.startEngine()
                } else if activeRole == .alwaysAlive && self.alwaysAliveEnabled && !paused {
                    try? self.startEngine()
                } else {
                    self.dsp.bufferLock.withLock { self.dsp.role = .idle }
                }
            }
        }
    }

    private func stopAudioGraphOnly() {
        if let obs = audioConfigObserver {
            NotificationCenter.default.removeObserver(obs)
            audioConfigObserver = nil
        }
        guard let engine = audioEngine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        audioEngine = nil
    }

    private func stopEngine() {
        stopAudioGraphOnly()
        dsp.bufferLock.withLock { dsp.role = .idle }
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let gen = await self.whisperWorker.markActivity()
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled else { return }
            let activeRole = self.dsp.bufferLock.withLock { self.dsp.role }
            guard activeRole != .activeDictation, self.assistantTranscribeTask == nil else { return }
            await self.whisperWorker.unloadIfUnused(expectedGen: gen)
        }
    }

    private func requestMicPermissionIfNeeded() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    cont.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }
}
