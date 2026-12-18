import AppKit
import AVFoundation
import Carbon.HIToolbox
import Darwin
import Foundation
import os.log

enum RuntimePorts {
    static func pickFreeLoopbackPort(fallback: Int) -> Int {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return fallback }
        defer { Darwin.close(sock) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindOk = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOk == 0 else { return fallback }

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameOk = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(sock, sa, &len)
            }
        }
        guard nameOk == 0 else { return fallback }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}

struct RuntimePaths {
    let dataDir: URL
    let resourcesDir: URL
    let rustCoreBin: URL?
    let llamaServerBin: URL?
    let handsBin: URL?
    let ocrBin: URL?
    let pythonBin: URL?
    let pythonBackendDir: URL?

    static func migrateLegacyDataDirectoryIfNeeded(from legacyDir: URL, to dashDir: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacyDir.path) else { return }

        if !fm.fileExists(atPath: dashDir.path) {
            try? fm.moveItem(at: legacyDir, to: dashDir)
        } else {
            let entries = (try? fm.contentsOfDirectory(atPath: legacyDir.path)) ?? []
            for name in entries {
                let src = legacyDir.appendingPathComponent(name)
                let dstName = name.hasPrefix("nus-core.db")
                    ? name.replacingOccurrences(of: "nus-core.db", with: "dash-core.db")
                    : name
                let dst = dashDir.appendingPathComponent(dstName)
                if !fm.fileExists(atPath: dst.path) {
                    try? fm.moveItem(at: src, to: dst)
                }
            }
        }

        for suffix in ["", "-wal", "-shm"] {
            let legacyDb = dashDir.appendingPathComponent("nus-core.db\(suffix)")
            let dashDb = dashDir.appendingPathComponent("dash-core.db\(suffix)")
            if fm.fileExists(atPath: legacyDb.path) && !fm.fileExists(atPath: dashDb.path) {
                try? fm.moveItem(at: legacyDb, to: dashDb)
            }
        }
    }

    static func discover() -> RuntimePaths {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let legacyDir = support.appendingPathComponent("NusCompanion", isDirectory: true)
        let dataDir = support.appendingPathComponent("Dash", isDirectory: true)
        migrateLegacyDataDirectoryIfNeeded(from: legacyDir, to: dataDir)
        try? fm.createDirectory(at: dataDir, withIntermediateDirectories: true)

        // Locate repo root when running unbundled (`swift run` / `.build/release`)
        var repoRoot: URL?
        var cursor = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<5 {
            if fm.fileExists(atPath: cursor.appendingPathComponent("rules/identity.yaml").path) {
                repoRoot = cursor
                break
            }
            cursor = cursor.deletingLastPathComponent()
        }
        if repoRoot == nil {
            var exeCursor = Bundle.main.bundleURL
            for _ in 0..<6 {
                if fm.fileExists(atPath: exeCursor.appendingPathComponent("rules/identity.yaml").path) {
                    repoRoot = exeCursor
                    break
                }
                exeCursor = exeCursor.deletingLastPathComponent()
            }
        }

        let bundleRes = Bundle.main.resourceURL
        let resourcesDir: URL = {
            if let r = bundleRes, fm.fileExists(atPath: r.appendingPathComponent("rules/identity.yaml").path) {
                return r
            }
            return repoRoot ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        }()

        let binDir = bundleRes?.appendingPathComponent("bin", isDirectory: true)
        let exeDir = Bundle.main.executableURL?.deletingLastPathComponent()

        func firstExisting(_ candidates: [URL?]) -> URL? {
            for item in candidates {
                if let u = item, fm.isExecutableFile(atPath: u.path) {
                    return u
                }
            }
            return nil
        }

        let rustCoreBin = firstExisting([
            binDir?.appendingPathComponent("dash-core"),
            repoRoot?.appendingPathComponent("rust-core/target/release/dash-core"),
            repoRoot?.appendingPathComponent("rust-core/target/debug/dash-core"),
        ])

        let llamaServerBin = firstExisting([
            binDir?.appendingPathComponent("llama-server"),
            URL(fileURLWithPath: "/opt/homebrew/bin/llama-server"),
            URL(fileURLWithPath: "/usr/local/bin/llama-server"),
        ])

        let handsBin = firstExisting([
            binDir?.appendingPathComponent("dash-hands"),
            exeDir?.appendingPathComponent("dash-hands"),
            repoRoot?.appendingPathComponent("swift-app/.build/release/dash-hands"),
            repoRoot?.appendingPathComponent("swift-app/.build/debug/dash-hands"),
        ])

        let ocrBin = firstExisting([
            binDir?.appendingPathComponent("dash-ocr"),
            exeDir?.appendingPathComponent("dash-ocr"),
            repoRoot?.appendingPathComponent("swift-app/.build/release/dash-ocr"),
            repoRoot?.appendingPathComponent("swift-app/.build/debug/dash-ocr"),
        ])

        let pythonBin = firstExisting([
            bundleRes?.appendingPathComponent("python/bin/python3"),
            bundleRes?.appendingPathComponent("python/bin/python"),
            repoRoot?.appendingPathComponent("python-backend/.venv/bin/python"),
            repoRoot?.appendingPathComponent(".venv/bin/python"),
            URL(fileURLWithPath: "/usr/bin/python3"),
        ])

        let pythonBackendDir: URL? = {
            if let b = bundleRes?.appendingPathComponent("python-backend"), fm.fileExists(atPath: b.appendingPathComponent("main.py").path) {
                return b
            }
            if let r = repoRoot?.appendingPathComponent("python-backend"), fm.fileExists(atPath: r.appendingPathComponent("main.py").path) {
                return r
            }
            return nil
        }()

        return RuntimePaths(
            dataDir: dataDir,
            resourcesDir: resourcesDir,
            rustCoreBin: rustCoreBin,
            llamaServerBin: llamaServerBin,
            handsBin: handsBin,
            ocrBin: ocrBin,
            pythonBin: pythonBin,
            pythonBackendDir: pythonBackendDir
        )
    }
}

@main
struct DashMain {
    @MainActor
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        ProcessInfo.processInfo.disableSuddenTermination()
        ProcessInfo.processInfo.disableAutomaticTermination("Keep Dash and clean shutdown lifecycle active")
        let args = CommandLine.arguments
        if args.contains("--verify-logic") {
            let ok = RuntimeSelfTest.verifyLogic()
            exit(ok ? 0 : 1)
        }
        if args.contains("--verify-runtime") {
            let group = DispatchGroup()
            group.enter()
            var ok = false
            Task {
                ok = await RuntimeSelfTest.verifyRuntime()
                group.leave()
            }
            while group.wait(timeout: .now() + 0.05) == .timedOut {
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
            }
            exit(ok ? 0 : 1)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

@MainActor
enum RuntimeSelfTest {
    static func verifyLogic() -> Bool {
        let hk = HotkeyManager()
        var aliveToggled = 0
        var pttStarted = 0
        var pttEnded = 0
        var lockedToggled = 0
        var cancelled = 0
        var spaced = 0

        hk.onAlwaysAliveToggle = { aliveToggled += 1 }
        hk.onDictationHoldStart = { pttStarted += 1 }
        hk.onDictationHoldEnd = { pttEnded += 1 }
        hk.onDictationLockedToggle = { lockedToggled += 1 }
        hk.onDictationCancel = { cancelled += 1 }
        hk.onSpaceInterrupt = { spaced += 1; return true }

        // Simulate Double-Press Left Option
        hk.processFlagsChanged(keyCode: kVK_Option, isOptionDown: true, hasOtherMods: false, uptime: 10.00)
        hk.processFlagsChanged(keyCode: kVK_Option, isOptionDown: false, hasOtherMods: false, uptime: 10.08)
        hk.processFlagsChanged(keyCode: kVK_Option, isOptionDown: true, hasOtherMods: false, uptime: 10.20)
        hk.processFlagsChanged(keyCode: kVK_Option, isOptionDown: false, hasOtherMods: false, uptime: 10.26)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))

        // Simulate Hold Right Option (wait real holdThreshold so hold timer fires)
        hk.processFlagsChanged(keyCode: kVK_RightOption, isOptionDown: true, hasOtherMods: false, uptime: 20.00)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.35))
        hk.processFlagsChanged(keyCode: kVK_RightOption, isOptionDown: false, hasOtherMods: false, uptime: 20.65)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))

        // Simulate Double-Press Right Option -> Locked Dictation -> Esc cancel
        hk.processFlagsChanged(keyCode: kVK_RightOption, isOptionDown: true, hasOtherMods: false, uptime: 30.00)
        hk.processFlagsChanged(keyCode: kVK_RightOption, isOptionDown: false, hasOtherMods: false, uptime: 30.06)
        hk.processFlagsChanged(keyCode: kVK_RightOption, isOptionDown: true, hasOtherMods: false, uptime: 30.18)
        hk.processFlagsChanged(keyCode: kVK_RightOption, isOptionDown: false, hasOtherMods: false, uptime: 30.24)
        _ = hk.processKeyDown(keyCode: kVK_Escape, hasMods: false)
        _ = hk.processKeyDown(keyCode: kVK_Space, hasMods: false)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))

        let wakeOk = AudioCaptureManager.containsInterruptWakeWord("Dash pause please")
            && AudioCaptureManager.containsInterruptWakeWord("Hey Siya stop")

        let brandOk = DashboardTab.allCases.allSatisfy {
            !$0.rawValue.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).contains("nus")
        } && AIProvider.allCases.allSatisfy {
            !$0.displayName.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).contains("nus")
        }

        var testSettings = AppSettings.default
        testSettings.smart = true
        testSettings.setModel("gemini-3.1-pro-test", for: "gemini")
        let smartModelOk = testSettings.modelName(for: "gemini") == "gemini-3.1-pro-test"
            && testSettings.models["gemini"]?.fast == "gemini-3.5-flash"

        let migTmp = FileManager.default.temporaryDirectory.appendingPathComponent("dash-mig-\(UUID().uuidString)")
        let migLegacy = migTmp.appendingPathComponent("NusCompanion")
        let migDash = migTmp.appendingPathComponent("Dash")
        try? FileManager.default.createDirectory(at: migLegacy.appendingPathComponent("models"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: migLegacy.appendingPathComponent("nus-core.db").path, contents: Data("db".utf8))
        FileManager.default.createFile(atPath: migLegacy.appendingPathComponent("models/Qwen3.5-4B-Q4_K_M.gguf").path, contents: Data("g".utf8))
        RuntimePaths.migrateLegacyDataDirectoryIfNeeded(from: migLegacy, to: migDash)
        let migrationOk = FileManager.default.fileExists(atPath: migDash.appendingPathComponent("dash-core.db").path)
            && FileManager.default.fileExists(atPath: migDash.appendingPathComponent("models/Qwen3.5-4B-Q4_K_M.gguf").path)
        try? FileManager.default.removeItem(at: migTmp)

        let audioMgr = AudioCaptureManager()
        let vadOk = audioMgr.ensureVADLoaded()
        let speechMgr = SpeechOutputManager()
        let synth = speechMgr.verifyVoiceSynthesis()
        let voiceOk = synth.bytes > 0

        // Verify Shift+RightOption does not trigger hold dictation and simultaneous Left+Right Option release doesn't stick.
        let hkEdge = HotkeyManager()
        var shiftBlockedOk = true
        hkEdge.onDictationHoldStart = { shiftBlockedOk = false }
        hkEdge.processFlagsChanged(keyCode: kVK_RightOption, isOptionDown: true, hasOtherMods: true, uptime: 40.00)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.30))
        hkEdge.processFlagsChanged(keyCode: kVK_RightOption, isOptionDown: false, hasOtherMods: true, uptime: 40.35)
        var dualReleaseLeft = 0
        hkEdge.onAlwaysAliveToggle = { dualReleaseLeft += 1 }
        hkEdge.routeModifierFlags(keyCode: kVK_RightOption, rawFlags: 0x00080040, hasOption: true, hasOtherMods: false, uptime: 50.00)
        hkEdge.routeModifierFlags(keyCode: kVK_Option, rawFlags: 0x00080060, hasOption: true, hasOtherMods: false, uptime: 50.05)
        hkEdge.routeModifierFlags(keyCode: kVK_Option, rawFlags: 0x00080040, hasOption: true, hasOtherMods: false, uptime: 50.10)
        hkEdge.routeModifierFlags(keyCode: kVK_Option, rawFlags: 0x00080060, hasOption: true, hasOtherMods: false, uptime: 50.20)
        hkEdge.routeModifierFlags(keyCode: kVK_Option, rawFlags: 0x00080040, hasOption: true, hasOtherMods: false, uptime: 50.25)
        hkEdge.routeModifierFlags(keyCode: kVK_RightOption, rawFlags: 0x00000000, hasOption: false, hasOtherMods: false, uptime: 50.30)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))

        // Verify Knot layout anchoring in all four quadrants, fast auto-roam target geometry, Stop toggle, & manual drag preservation.
        let screenRect = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let topLeftLayout = KnotOverlayWindow.computeFloatingLayout(knotCenter: NSPoint(x: 90, y: 820), visibleFrame: screenRect, hasCards: true)
        let bottomRightLayout = KnotOverlayWindow.computeFloatingLayout(knotCenter: NSPoint(x: 1350, y: 90), visibleFrame: screenRect, hasCards: true)
        let knotLayoutOk = !topLeftLayout.knotOnRight && topLeftLayout.cardsBelow && bottomRightLayout.knotOnRight && !bottomRightLayout.cardsBelow

        let roamStart = NSPoint(x: 1350, y: 95)
        let roamTarget = KnotOverlayWindow.pickNextRoamTarget(from: roamStart, visibleFrame: screenRect)
        let roamDist = hypot(roamTarget.x - roamStart.x, roamTarget.y - roamStart.y)
        let avoidsPillZone = !(abs(roamTarget.x - screenRect.midX) < 145 && roamTarget.y < screenRect.minY + 115)
        let knotRoamTargetOk = roamDist >= 220.0 && avoidsPillZone && screenRect.contains(roamTarget)

        let speechSanitizeOk = SpeechOutputManager.normalizeSpeechText("Checking now. <tool_call><function=read_screen_ocr></function></tool_call>").trimmingCharacters(in: .whitespacesAndNewlines) == "Checking now."
            && SpeechOutputManager.normalizeSpeechText("{\"name\": \"read_screen_ocr\", \"arguments\": {}}").isEmpty
            && SpeechOutputManager.normalizeSpeechText("Ready <toolcall <function=readscreenocr </function </toolcall").trimmingCharacters(in: .whitespacesAndNewlines) == "Ready."

        let cueChoicesOk = SpeechOutputManager.pickThinkingCueChoice(roll: 0) == .waitLetMeThink
            && SpeechOutputManager.pickThinkingCueChoice(roll: 1) == .hmmWorkingOnIt
            && SpeechOutputManager.pickThinkingCueChoice(roll: 2) == .silence
            && ThinkingCueChoice.waitLetMeThink.phrase == "Wait! Lemme think."
            && ThinkingCueChoice.hmmWorkingOnIt.phrase == "Hmm, I'm working on it."
            && ThinkingCueChoice.silence.phrase == nil
        let cue1Bytes = SpeechOutputManager.renderPhraseToAudioData("Wait! Lemme think.", preferredVoice: synth.voiceName).count
        let cue2Bytes = SpeechOutputManager.renderPhraseToAudioData("Hmm, I'm working on it.", preferredVoice: synth.voiceName).count
        let humOk = cueChoicesOk && cue1Bytes > 2000 && cue2Bytes > 2000

        let unloadLockOk = !AppDelegate.shouldAllowBackgroundLocalWarm(
                provider: "local", installed: true, running: false, downloading: false, alreadyAutoWarmed: false, manuallyUnloaded: true
            )
            && !AppDelegate.shouldAllowProactiveEvaluation(
                provider: "local", proactiveEnabled: true, modelInstalled: true, modelRunning: false, manuallyUnloaded: false
            )
            && !AppDelegate.shouldAllowProactiveEvaluation(
                provider: "local", proactiveEnabled: true, modelInstalled: true, modelRunning: true, manuallyUnloaded: true
            )
            && AppDelegate.shouldAllowProactiveEvaluation(
                provider: "gemini", proactiveEnabled: true, modelInstalled: false, modelRunning: false, manuallyUnloaded: true
            )
        var clauseBuf = "Hello there. How can I help today"
        let poppedClauses = SpeechOutputManager.popSpeakableClauses(from: &clauseBuf, flush: false)
        let flushedClauses = SpeechOutputManager.popSpeakableClauses(from: &clauseBuf, flush: true)
        let streamClauseOk = poppedClauses == ["Hello there."] && flushedClauses == ["How can I help today"]
        let lightningSvgOk = !KnotLightningCircleShape().path(in: CGRect(x: 0, y: 0, width: 15, height: 15)).isEmpty

        let legacySettingsJson = #"{"provider":"local"}"#.data(using: .utf8)!
        let decodedDefaults = try? JSONDecoder().decode(AppSettings.self, from: legacySettingsJson)
        let settingsDefaultOk = (decodedDefaults?.hideDockIcon == true) && (decodedDefaults?.proactiveIntervalSec == 40)

        var knotDragOk = true
        if !NSScreen.screens.isEmpty {
            let defaults = UserDefaults.standard
            let oldHas = defaults.object(forKey: "DashKnotHasCustomCenter")
            let oldX = defaults.object(forKey: "DashKnotCustomCenterX")
            let oldY = defaults.object(forKey: "DashKnotCustomCenterY")
            let oldRoam = defaults.object(forKey: KnotOverlayWindow.autoRoamEnabledKey)
            defer {
                if let oldHas { defaults.set(oldHas, forKey: "DashKnotHasCustomCenter") } else { defaults.removeObject(forKey: "DashKnotHasCustomCenter") }
                if let oldX { defaults.set(oldX, forKey: "DashKnotCustomCenterX") } else { defaults.removeObject(forKey: "DashKnotCustomCenterX") }
                if let oldY { defaults.set(oldY, forKey: "DashKnotCustomCenterY") } else { defaults.removeObject(forKey: "DashKnotCustomCenterY") }
                if let oldRoam { defaults.set(oldRoam, forKey: KnotOverlayWindow.autoRoamEnabledKey) } else { defaults.removeObject(forKey: KnotOverlayWindow.autoRoamEnabledKey) }
            }
            defaults.removeObject(forKey: "DashKnotHasCustomCenter")
            let testState = DashAppState()
            testState.knotAutoRoamEnabled = false
            let panel = KnotOverlayWindow(state: testState)
            defer { panel.stopAutoRoam() }
            let startOrigin = panel.frame.origin
            panel.beginKnotDrag(startMouse: NSPoint(x: 1200, y: 120))
            panel.dragKnot(to: NSPoint(x: 800, y: 420))
            panel.endKnotDrag(didDrag: true)
            let draggedOrigin = panel.frame.origin
            knotDragOk = abs(draggedOrigin.x - startOrigin.x) > 50
                && abs(draggedOrigin.y - startOrigin.y) > 50
                && !testState.showAskField
                && !testState.knotAutoRoamEnabled
        }

        let pillVm = PillViewModel()
        pillVm.mode = .pushToTalk
        pillVm.animateRightOptionDictation = true
        pillVm.audioLevel = 0.65
        pillVm.finishDictationToIdle()
        let pillIdleOk = pillVm.mode == .idle && !pillVm.animateRightOptionDictation && pillVm.audioLevel == 0.0

        let echoFilteredOk = AudioCaptureManager.isLikelyAssistantEcho("hello there I am dash", activeSpokenLowerText: "hello there i am dash ready to help")
            && !AudioCaptureManager.isLikelyAssistantEcho("hey dash stop", activeSpokenLowerText: "the weather outside is sunny")

        let selfFootprintMb = AppDelegate.currentAppPhysFootprintMb()
        let footprintOk = selfFootprintMb > 0 && selfFootprintMb < 2048

        let passed = aliveToggled == 1
            && pttStarted == 1
            && pttEnded == 1
            && lockedToggled == 1
            && cancelled == 1
            && spaced == 1
            && wakeOk
            && brandOk
            && smartModelOk
            && migrationOk
            && vadOk
            && voiceOk
            && shiftBlockedOk
            && dualReleaseLeft == 1
            && knotLayoutOk
            && knotRoamTargetOk
            && knotDragOk
            && pillIdleOk
            && speechSanitizeOk
            && humOk
            && unloadLockOk
            && streamClauseOk
            && lightningSvgOk
            && settingsDefaultOk
            && footprintOk
            && echoFilteredOk
        print("verifyLogic: alive=\(aliveToggled) ptt=(\(pttStarted),\(pttEnded)) locked=\(lockedToggled) cancel=\(cancelled) space=\(spaced) wake=\(wakeOk) brand=\(brandOk) smartModel=\(smartModelOk) migrate=\(migrationOk) vad=\(vadOk) voice=(\(synth.voiceName),\(synth.bytes)B) shiftGuard=\(shiftBlockedOk) dualOpt=\(dualReleaseLeft) knot=\(knotLayoutOk) knotRoam=\(knotRoamTargetOk) knotDrag=\(knotDragOk) pillIdle=\(pillIdleOk) speechSan=\(speechSanitizeOk) cues=\(humOk)(\(cue1Bytes)B,\(cue2Bytes)B) unloadLock=\(unloadLockOk) streamClause=\(streamClauseOk) svg=\(lightningSvgOk) defaults=\(settingsDefaultOk) memMB=\(selfFootprintMb) echo=\(echoFilteredOk) => \(passed)")
        return passed
    }

    static func verifyRuntime() async -> Bool {
        let paths = RuntimePaths.discover()
        guard let rustBin = paths.rustCoreBin, let pyBin = paths.pythonBin, let pyDir = paths.pythonBackendDir else {
            fputs("Missing binary/path: rust=\(String(describing: paths.rustCoreBin)) py=\(String(describing: paths.pythonBin)) dir=\(String(describing: paths.pythonBackendDir))\n", stderr)
            return false
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dash-verify-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let token = UUID().uuidString
        let rustPort = RuntimePorts.pickFreeLoopbackPort(fallback: 18522)
        var pyPort = RuntimePorts.pickFreeLoopbackPort(fallback: 18521)
        if pyPort == rustPort { pyPort += 1 }
        let myPid = ProcessInfo.processInfo.processIdentifier

        let rustProc = Process()
        rustProc.executableURL = rustBin
        rustProc.arguments = [
            "--port", "\(rustPort)",
            "--data-dir", tmp.path,
            "--resources-dir", paths.resourcesDir.path,
            "--ipc-token", token,
            "--parent-pid", "\(myPid)",
        ]
        var rEnv = ProcessInfo.processInfo.environment
        if let llama = paths.llamaServerBin {
            rEnv["DASH_LLAMA_SERVER_BIN"] = llama.path
        }
        rustProc.environment = rEnv

        let ocrService = ScreenCaptureOCRService(dataDir: tmp, ipcToken: token)
        ocrService.start()
        defer { ocrService.stop() }

        let pyProc = Process()
        pyProc.executableURL = pyBin
        pyProc.currentDirectoryURL = pyDir
        pyProc.arguments = [
            pyDir.appendingPathComponent("main.py").path,
            "--port", "\(pyPort)",
            "--data-dir", tmp.path,
            "--ipc-token", token,
            "--parent-pid", "\(myPid)",
        ]
        var pEnv = ProcessInfo.processInfo.environment
        pEnv["DASH_CORE_PORT"] = "\(rustPort)"
        pEnv["DASH_CORE_CERT_PATH"] = tmp.appendingPathComponent("tls/cert.pem").path
        pEnv["DASH_RULES_DIR"] = paths.resourcesDir.appendingPathComponent("rules").path
        pEnv["DASH_EMBEDDINGS_DIR"] = paths.resourcesDir.appendingPathComponent("memory/embeddings").path
        if let ocr = paths.ocrBin { pEnv["DASH_OCR_BIN"] = ocr.path }
        pEnv["DASH_NATIVE_OCR_SOCK"] = ocrService.socketPathValue
        pEnv["DASH_IPC_TOKEN"] = token
        pEnv["PYTHONPATH"] = pyDir.path
        pEnv["PYTHONDONTWRITEBYTECODE"] = "1"
        pyProc.environment = pEnv

        do {
            try rustProc.run()
            defer {
                if rustProc.isRunning {
                    rustProc.terminate()
                    usleep(200_000)
                    if rustProc.isRunning { Darwin.kill(rustProc.processIdentifier, SIGKILL) }
                }
            }

            let certFile = tmp.appendingPathComponent("tls/cert.pem")
            for _ in 0..<50 {
                if FileManager.default.fileExists(atPath: certFile.path) { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }

            let client = CoreClient(dataDir: tmp, rustPort: rustPort, pythonPort: pyPort, ipcToken: token)
            var rReady = false
            for _ in 0..<80 {
                if await client.healthRust() { rReady = true; break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard rReady else {
                fputs("Rust core failed to become healthy over HTTPS\n", stderr)
                return false
            }

            try pyProc.run()
            defer {
                if pyProc.isRunning {
                    pyProc.terminate()
                    usleep(150_000)
                    if pyProc.isRunning { Darwin.kill(pyProc.processIdentifier, SIGKILL) }
                }
            }

            var pReady = false
            for _ in 0..<100 {
                if await client.healthPython() { pReady = true; break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard pReady else {
                fputs("Python backend failed to become healthy over HTTPS\n", stderr)
                return false
            }

            _ = try await client.fetchSettings()
            let entries = try await client.listDirectory(tmp.path)
            _ = entries
            let blockedOk: Bool
            do {
                _ = try await client.readFile("~/.ssh/id_rsa")
                blockedOk = false
            } catch {
                blockedOk = true
            }
            let handsPing = await HandsController(binaryURL: paths.handsBin).runCommand("ping")
            let status = try await client.fetchModelStatus()
            let nativeOcrPayload = await ocrService.captureAndOCR(promptIfMissing: false)
            let nativeOcrWired = nativeOcrPayload.ok || nativeOcrPayload.permissionDenied || !nativeOcrPayload.error.isEmpty
            print("verifyRuntime: rust=true python=true hands_ping=\(handsPing.ok) blocked_ssh=\(blockedOk) native_ocr_wired=\(nativeOcrWired) model_name=\(status.modelName)")
            return blockedOk && handsPing.ok && nativeOcrWired
        } catch {
            fputs("verifyRuntime error: \(error)\n", stderr)
            return false
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let hideDockDefaultsKey = "DashHideDockIcon"
    private let paths = RuntimePaths.discover()
    private let ipcToken = UUID().uuidString
    private let rustPort = RuntimePorts.pickFreeLoopbackPort(fallback: 18422)
    private lazy var pythonPort: Int = {
        let p = RuntimePorts.pickFreeLoopbackPort(fallback: 18421)
        return p == rustPort ? p + 1 : p
    }()
    private lazy var coreClient = CoreClient(dataDir: paths.dataDir, rustPort: rustPort, pythonPort: pythonPort, ipcToken: ipcToken)
    private var signalSources: [DispatchSourceSignal] = []

    private let appState = DashAppState()
    private let hotkeyManager = HotkeyManager()
    private let audioManager = AudioCaptureManager()
    private let speechManager = SpeechOutputManager()
    private let textInjector = TextInjector()
    private let proactiveWatcher = ProactiveWatcher()
    private lazy var handsController = HandsController(binaryURL: paths.handsBin)
    private lazy var screenOCRService = ScreenCaptureOCRService(dataDir: paths.dataDir, ipcToken: ipcToken)
    private var workspaceObserver: NSObjectProtocol?

    private lazy var pillPanel = FloatingPillPanel()
    private var pillViewModel: PillViewModel { pillPanel.viewModel }
    private var knotOverlay: KnotOverlayWindow?
    private var dashboardController: DashboardWindowController?
    private var statusItem: NSStatusItem?
    private var statusModelItem: NSMenuItem?
    private var statusModelToggleItem: NSMenuItem?
    private var statusHideDockItem: NSMenuItem?
    private var statusProactiveItem: NSMenuItem?
    private var fastDownloadTask: Task<Void, Never>?
    private var lastProactiveFingerprint: String = ""

    private let logger = Logger(subsystem: "com.dash.assistant", category: "runtime")
    private var rustProcess: Process?
    private var pythonProcess: Process?
    private var pollTimer: Timer?
    private var isPolling = false
    private var hasAutoTriggeredModelDownload = false
    private var hasAutoWarmedLocalModel = false
    private var userManuallyUnloadedModel = false
    private var isUnloadingModel = false
    private var errorResetTask: Task<Void, Never>?
    private var doneResetTask: Task<Void, Never>?
    private var thinkingCueTask: Task<Void, Never>?
    private var isShuttingDown = false
    private var isTurnBusy = false
    private var isDictating = false
    private var isDictatingViaRightOption = false
    private var isLockedDictating = false
    private var alwaysAliveStarted = false
    private var dictationSessionGen: UInt64 = 0
    private var recentHistory: [[String: String]] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let hideDockAtLaunch = UserDefaults.standard.object(forKey: Self.hideDockDefaultsKey) as? Bool ?? true
        NSApp.setActivationPolicy(hideDockAtLaunch ? .accessory : .regular)
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0, directory: nil)
        let logoURL = paths.resourcesDir.appendingPathComponent("resources/logo.png")
        let bundledLogo = paths.resourcesDir.appendingPathComponent("logo.png")
        let chosenLogo = FileManager.default.fileExists(atPath: bundledLogo.path) ? bundledLogo : logoURL
        if let appIcon = NSImage(contentsOf: chosenLogo) {
            NSApp.applicationIconImage = appIcon
            appState.logoPath = chosenLogo.path
        }
        appState.rustPort = rustPort
        appState.pythonPort = pythonPort
        installSignalHandlers()
        setupMainMenu()
        setupStatusBar()
        wireCallbacks()
        setupHotkeysAndVoiceCallbacks()

        dashboardController = DashboardWindowController(state: appState)
        knotOverlay = KnotOverlayWindow(state: appState)

        appState.handsReady = handsController.isAvailable
        refreshPermissionBadges()

        screenOCRService.start()
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let name = app.localizedName else { return }
            Task { @MainActor [weak self] in
                self?.screenOCRService.updateLastNonDashApp(name)
            }
        }

        knotOverlay?.showOverlay()
        pillPanel.showAboveDock()
        dashboardController?.showAndFocus()
        speechManager.prewarmThinkingPhrasesIfNeeded()

        startSubprocessesAndBoot()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        isShuttingDown = true
        pollTimer?.invalidate()
        proactiveWatcher.stop()
        knotOverlay?.stopAutoRoam()
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
        screenOCRService.stop()
        hotkeyManager.stop()
        audioManager.stopAlwaysAliveLoop()
        speechManager.stop()
        terminateSubprocesses()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        dashboardController?.showAndFocus()
        return true
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                NSApp.terminate(nil)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Open Dash Dashboard", action: #selector(openDashboardMenu), keyEquivalent: "o")
        appMenu.addItem(withTitle: "Toggle Quick Ask", action: #selector(toggleQuickAskMenu), keyEquivalent: "k")
        appMenu.addItem(withTitle: "Toggle Always-Alive Mic", action: #selector(toggleAlwaysAliveMenu), keyEquivalent: "m")
        appMenu.addItem(withTitle: "Toggle Island Mode", action: #selector(toggleIslandMenu), keyEquivalent: "i")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit Dash", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let iconURL = paths.resourcesDir.appendingPathComponent("resources/tray-icon.png")
        let fallbackIconURL = paths.resourcesDir.appendingPathComponent("tray-icon.png")
        let chosen = FileManager.default.fileExists(atPath: iconURL.path) ? iconURL : fallbackIconURL
        if let img = NSImage(contentsOf: chosen) {
            img.size = NSSize(width: 18, height: 18)
            img.isTemplate = true
            item.button?.image = img
        } else {
            item.button?.image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Dash")
        }

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: "Open Dash Dashboard", action: #selector(openDashboardMenu), keyEquivalent: "o")
        menu.addItem(withTitle: "Toggle Quick Ask", action: #selector(toggleQuickAskMenu), keyEquivalent: "k")
        menu.addItem(withTitle: "Toggle Always-Alive Mic (Left ⌥×2)", action: #selector(toggleAlwaysAliveMenu), keyEquivalent: "m")
        menu.addItem(withTitle: "Toggle Island Mode", action: #selector(toggleIslandMenu), keyEquivalent: "i")

        let dockItem = NSMenuItem(title: "Hide Dock Icon (Menu Bar Only)", action: #selector(toggleHideDockMenu), keyEquivalent: "")
        dockItem.state = appState.settings.hideDockIcon ? .on : .off
        menu.addItem(dockItem)
        statusHideDockItem = dockItem

        let proItem = NSMenuItem(title: "Proactive Voice Agent", action: #selector(toggleProactiveMenu), keyEquivalent: "")
        proItem.state = appState.settings.proactive ? .on : .off
        menu.addItem(proItem)
        statusProactiveItem = proItem

        menu.addItem(NSMenuItem.separator())
        let mStatus = NSMenuItem(title: "Local Qwen: Checking...", action: nil, keyEquivalent: "")
        mStatus.isEnabled = false
        menu.addItem(mStatus)
        statusModelItem = mStatus

        let mToggle = NSMenuItem(title: "Wake Local Server", action: #selector(toggleLocalModelMenu), keyEquivalent: "")
        menu.addItem(mToggle)
        statusModelToggleItem = mToggle

        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit Dash", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        statusHideDockItem?.state = appState.settings.hideDockIcon ? .on : .off
        statusProactiveItem?.state = appState.settings.proactive ? .on : .off
        if let st = appState.modelStatus {
            if st.downloading {
                statusModelItem?.title = "Local Qwen: Downloading \(Int(st.downloadProgress * 100))%"
                statusModelToggleItem?.title = "Downloading Model..."
                statusModelToggleItem?.isEnabled = false
            } else if st.running {
                statusModelItem?.title = "Local Qwen: Loaded (\(st.rssMb) MB)"
                statusModelToggleItem?.title = "Unload Local RAM"
                statusModelToggleItem?.isEnabled = true
            } else if st.installed {
                statusModelItem?.title = "Local Qwen: Unloaded"
                statusModelToggleItem?.title = "Wake Local Server"
                statusModelToggleItem?.isEnabled = true
            } else {
                statusModelItem?.title = "Local Qwen: Not Downloaded"
                statusModelToggleItem?.title = "Download Local Qwen 3.5"
                statusModelToggleItem?.isEnabled = true
            }
        }
    }

    @objc private func openDashboardMenu() { dashboardController?.showAndFocus() }
    @objc private func toggleHideDockMenu() {
        var s = appState.settings
        s.hideDockIcon.toggle()
        UserDefaults.standard.set(s.hideDockIcon, forKey: Self.hideDockDefaultsKey)
        NSApp.setActivationPolicy(s.hideDockIcon ? .accessory : .regular)
        saveSettingsAsync(s, keyPatch: nil)
    }
    @objc private func toggleProactiveMenu() {
        var s = appState.settings
        s.proactive.toggle()
        saveSettingsAsync(s, keyPatch: nil)
    }
    @objc private func toggleLocalModelMenu() {
        if appState.modelStatus?.running == true {
            appState.onUnloadModel?()
        } else {
            appState.onEnsureModel?()
        }
    }
    @objc private func toggleQuickAskMenu() {
        appState.showAskField.toggle()
        appState.showBubbleOnKnot = false
        knotOverlay?.showOverlay()
        if appState.showAskField {
            NSApp.activate(ignoringOtherApps: true)
            knotOverlay?.makeKeyAndOrderFront(nil)
        } else {
            knotOverlay?.resignKey()
        }
    }
    @objc private func toggleAlwaysAliveMenu() { toggleAlwaysAlive() }
    @objc private func toggleIslandMenu() {
        var s = appState.settings
        s.islandMode.toggle()
        saveSettingsAsync(s, keyPatch: nil)
    }

    private func startSubprocessesAndBoot() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.launchRustCore()
            let certURL = self.paths.dataDir.appendingPathComponent("tls/cert.pem")
            for _ in 0..<60 {
                if FileManager.default.fileExists(atPath: certURL.path) { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            self.coreClient.resetSession()

            for _ in 0..<120 {
                if await self.coreClient.healthRust() {
                    self.appState.rustReady = true
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }

            self.launchPythonBackend()
            for _ in 0..<120 {
                if await self.coreClient.healthPython() {
                    self.appState.pythonReady = true
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }

            await self.refreshAllState()
            if self.appState.settings.alwaysAlive {
                self.enableAlwaysAliveLoop()
            } else {
                // Only load tiny SileroVAD (~35 MB) at launch; WhisperKit loads on demand when speaking/dictating to keep RAM under cap.
                let audio = self.audioManager
                Task.detached(priority: .utility) {
                    _ = await audio.ensureVADLoaded()
                }
            }
            self.autoEnsureLocalModelIfNeeded()
            self.startPollingAndProactive()
        }
    }

    private func launchRustCore() {
        guard let rustBin = paths.rustCoreBin else { return }
        if rustProcess?.isRunning == true { return }
        let proc = Process()
        proc.executableURL = rustBin
        proc.arguments = [
            "--port", "\(rustPort)",
            "--data-dir", paths.dataDir.path,
            "--resources-dir", paths.resourcesDir.path,
            "--ipc-token", ipcToken,
            "--parent-pid", "\(ProcessInfo.processInfo.processIdentifier)",
        ]
        var env = ProcessInfo.processInfo.environment
        if let llama = paths.llamaServerBin {
            env["DASH_LLAMA_SERVER_BIN"] = llama.path
            let libDir = llama.deletingLastPathComponent().appendingPathComponent("lib")
            if FileManager.default.fileExists(atPath: libDir.path) {
                let metalSo = libDir.appendingPathComponent("libggml-metal.so")
                if FileManager.default.fileExists(atPath: metalSo.path) {
                    env["GGML_BACKEND_PATH"] = metalSo.path
                }
                env["DYLD_LIBRARY_PATH"] = libDir.path
            }
        }
        proc.environment = env
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.appState.rustReady = false
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !self.isShuttingDown { self.launchRustCore() }
            }
        }
        try? proc.run()
        rustProcess = proc
    }

    private func launchPythonBackend() {
        guard let pyBin = paths.pythonBin, let pyDir = paths.pythonBackendDir else { return }
        if pythonProcess?.isRunning == true { return }
        let proc = Process()
        proc.executableURL = pyBin
        proc.currentDirectoryURL = pyDir
        proc.arguments = [
            pyDir.appendingPathComponent("main.py").path,
            "--port", "\(pythonPort)",
            "--data-dir", paths.dataDir.path,
            "--ipc-token", ipcToken,
            "--parent-pid", "\(ProcessInfo.processInfo.processIdentifier)",
        ]
        var env = ProcessInfo.processInfo.environment
        env["DASH_CORE_PORT"] = "\(rustPort)"
        env["DASH_CORE_CERT_PATH"] = paths.dataDir.appendingPathComponent("tls/cert.pem").path
        env["DASH_RULES_DIR"] = paths.resourcesDir.appendingPathComponent("rules").path
        env["DASH_EMBEDDINGS_DIR"] = paths.resourcesDir.appendingPathComponent("memory/embeddings").path
        if let ocr = paths.ocrBin { env["DASH_OCR_BIN"] = ocr.path }
        if let hands = paths.handsBin { env["DASH_HANDS_BIN"] = hands.path }
        env["DASH_NATIVE_OCR_SOCK"] = screenOCRService.socketPathValue
        env["DASH_IPC_TOKEN"] = ipcToken
        env["DASH_SELF_PID"] = "\(ProcessInfo.processInfo.processIdentifier)"
        env["PYTHONPATH"] = pyDir.path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        proc.environment = env
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.appState.pythonReady = false
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !self.isShuttingDown { self.launchPythonBackend() }
            }
        }
        try? proc.run()
        pythonProcess = proc
    }

    private func terminateSubprocesses() {
        let targets = [pythonProcess, rustProcess].compactMap { $0 }
        for proc in targets where proc.isRunning {
            proc.terminate()
        }
        let deadline = Date().addingTimeInterval(1.4)
        while Date() < deadline {
            if targets.allSatisfy({ !$0.isRunning }) {
                break
            }
            usleep(40_000)
        }
        for proc in targets where proc.isRunning {
            Darwin.kill(proc.processIdentifier, SIGKILL)
        }
        pythonProcess = nil
        rustProcess = nil
    }

    private func setupHotkeysAndVoiceCallbacks() {
        hotkeyManager.onDebugLog = { [weak self] msg in
            self?.logger.info("[Hotkey] \(msg, privacy: .public)")
        }
        audioManager.onDebugLog = { [weak self] msg in
            self?.logger.info("[Audio] \(msg, privacy: .public)")
        }
        textInjector.onDebugLog = { [weak self] msg in
            self?.logger.info("[Injector] \(msg, privacy: .public)")
        }
        audioManager.activeSpokenTextProvider = { [weak self] in
            self?.speechManager.activeSpokenLowerText ?? ""
        }

        _ = hotkeyManager.start(promptAccessibility: !AXIsProcessTrusted())

        hotkeyManager.onAlwaysAliveToggle = { [weak self] in
            self?.toggleAlwaysAlive()
        }

        hotkeyManager.onDictationHoldStart = { [weak self] in
            self?.startDictation(locked: false, viaRightOption: true)
        }

        hotkeyManager.onDictationHoldEnd = { [weak self] in
            self?.finishDictation()
        }

        hotkeyManager.onDictationLockedToggle = { [weak self] in
            guard let self else { return }
            if self.isLockedDictating {
                self.finishDictation()
            } else {
                self.startDictation(locked: true, viaRightOption: true)
            }
        }

        hotkeyManager.onDictationCancel = { [weak self] in
            self?.cancelDictation()
        }
        hotkeyManager.onDictationAbortDirty = { [weak self] in
            self?.cancelDictation()
        }

        hotkeyManager.onSpaceInterrupt = { [weak self] in
            guard let self else { return false }
            if self.speechManager.isSpeaking {
                self.speechManager.stop()
                self.appState.knotState = .idle
                return true
            }
            return false
        }

        pillViewModel.onStartHandsFreeDictation = { [weak self] in
            self?.startDictation(locked: true, viaRightOption: false)
        }
        pillViewModel.onConfirmHandsFreeDictation = { [weak self] in
            self?.finishDictation()
        }
        pillViewModel.onCancelHandsFreeDictation = { [weak self] in
            self?.cancelDictation()
        }
        pillViewModel.onToggleAlwaysAlive = { [weak self] in
            self?.toggleAlwaysAlive()
        }

        audioManager.onAudioLevel = { [weak self] level in
            guard let self else { return }
            self.appState.audioMeter.level = level
            // Bottom pill only animates while speaking via the Right Option dictation shortcut.
            if self.isDictating && self.isDictatingViaRightOption {
                self.pillViewModel.audioLevel = level
            }
        }

        audioManager.onAssistantUserSpeakingChanged = { [weak self] speaking in
            guard let self else { return }
            if speaking {
                if self.appState.knotState == .idle || self.appState.knotState == .done {
                    self.appState.knotState = .listening
                }
            } else {
                if self.appState.knotState == .listening {
                    self.appState.knotState = .idle
                }
            }
        }

        audioManager.onAssistantSpeechCommitted = { [weak self] in
            guard let self, !self.isTurnBusy, !self.isDictating else { return }
            self.doneResetTask?.cancel()
            self.errorResetTask?.cancel()
            self.appState.knotState = .thinking
            self.scheduleThinkingCueIfNeeded()
        }

        audioManager.onAssistantUtteranceDiscarded = { [weak self] in
            guard let self, !self.isTurnBusy, !self.isDictating else { return }
            self.cancelThinkingCue()
            if self.appState.knotState == .thinking {
                self.appState.knotState = .idle
            }
        }

        audioManager.onWakeInterruptDetected = { [weak self] _ in
            guard let self else { return }
            self.speechManager.stop()
            self.appState.knotState = .listening
        }

        speechManager.onEchoGuardChanged = { [weak self] outputtingAudio in
            self?.audioManager.setAssistantSpeaking(outputtingAudio)
        }

        speechManager.onSpeakingStateChanged = { [weak self] speaking in
            guard let self else { return }
            if speaking {
                self.cancelThinkingCue()
                self.doneResetTask?.cancel()
                self.appState.knotState = .speaking
            } else {
                if self.appState.knotState == .speaking {
                    self.appState.knotState = .idle
                }
            }
        }
    }

    nonisolated static func shouldAllowBackgroundLocalWarm(
        provider: String,
        installed: Bool,
        running: Bool,
        downloading: Bool,
        alreadyAutoWarmed: Bool,
        manuallyUnloaded: Bool
    ) -> Bool {
        provider == "local" && installed && !running && !downloading && !alreadyAutoWarmed && !manuallyUnloaded
    }

    nonisolated static func shouldAllowProactiveEvaluation(
        provider: String,
        proactiveEnabled: Bool,
        modelInstalled: Bool,
        modelRunning: Bool,
        manuallyUnloaded: Bool
    ) -> Bool {
        guard proactiveEnabled else { return false }
        if provider == "local" {
            return modelInstalled && modelRunning && !manuallyUnloaded
        }
        return true
    }

    private func autoEnsureLocalModelIfNeeded() {
        guard appState.settings.provider == "local",
              !userManuallyUnloadedModel,
              let st = appState.modelStatus else { return }
        if !st.installed && !st.downloading && !hasAutoTriggeredModelDownload {
            hasAutoTriggeredModelDownload = true
            Task { @MainActor [weak self] in
                try? await self?.coreClient.ensureModel()
                self?.scheduleFastDownloadProgressPoll()
            }
        } else if st.downloading && fastDownloadTask == nil {
            scheduleFastDownloadProgressPoll()
        } else if Self.shouldAllowBackgroundLocalWarm(
            provider: appState.settings.provider,
            installed: st.installed,
            running: st.running,
            downloading: st.downloading,
            alreadyAutoWarmed: hasAutoWarmedLocalModel,
            manuallyUnloaded: userManuallyUnloadedModel
        ) {
            // Warm once per launch when Local is active; never auto-reload after Unload until explicit user AI input or Wake.
            hasAutoWarmedLocalModel = true
            Task { @MainActor [weak self] in
                try? await self?.coreClient.ensureModel()
                if let latest = try? await self?.coreClient.fetchModelStatus(),
                   let self, !self.userManuallyUnloadedModel {
                    self.appState.modelStatus = latest
                }
            }
        }
    }

    private func scheduleFastDownloadProgressPoll() {
        fastDownloadTask?.cancel()
        fastDownloadTask = Task { @MainActor [weak self] in
            while let self, !self.isShuttingDown, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if let st = try? await self.coreClient.fetchModelStatus() {
                    self.appState.modelStatus = st
                    if !st.downloading { break }
                }
            }
            self?.fastDownloadTask = nil
        }
    }

    private func startPollingAndProactive() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isPolling, !self.isShuttingDown else { return }
                self.isPolling = true
                defer { self.isPolling = false }
                self.refreshPermissionBadges()
                async let stTask = try? self.coreClient.fetchModelStatus()
                async let rustOkTask = self.coreClient.healthRust()
                async let pyOkTask = self.coreClient.healthPython()
                if let st = await stTask, !self.isUnloadingModel {
                    self.appState.modelStatus = st
                    self.autoEnsureLocalModelIfNeeded()
                }
                self.appState.rustReady = await rustOkTask
                self.appState.pythonReady = await pyOkTask
                await self.updateMemoryFootprintAsync()
            }
        }

        // Proactive screen-aware voice commentary (~40s default on screen change); never wakes an unloaded local model.
        proactiveWatcher.start(
            checkIntervalSec: 12.0,
            cooldownSec: TimeInterval(appState.settings.proactiveIntervalSec)
        ) { [weak self] activeApp, winTitle in
            guard let self,
                  self.appState.pythonReady,
                  !self.isTurnBusy,
                  !self.isDictating,
                  !self.speechManager.isSpeaking,
                  Self.shouldAllowProactiveEvaluation(
                      provider: self.appState.settings.provider,
                      proactiveEnabled: self.appState.settings.proactive,
                      modelInstalled: self.appState.modelStatus?.installed ?? false,
                      modelRunning: self.appState.modelStatus?.running ?? false,
                      manuallyUnloaded: self.userManuallyUnloadedModel
                  ),
                  CGPreflightScreenCaptureAccess() else { return nil }
            let ocrRes = await self.screenOCRService.captureAndOCR(promptIfMissing: false)
            guard ocrRes.ok, !ocrRes.text.isEmpty else { return nil }
            let fingerprint = "\(ocrRes.activeApp)::\(ocrRes.windowTitle)::\(ocrRes.text.prefix(400))::\(ocrRes.text.count)"
            guard fingerprint != self.lastProactiveFingerprint else { return nil }
            let decision = try? await self.coreClient.evaluateProactive(
                activeApp: ocrRes.activeApp.isEmpty ? activeApp : ocrRes.activeApp,
                windowTitle: ocrRes.windowTitle.isEmpty ? winTitle : ocrRes.windowTitle,
                ocrText: ocrRes.text
            )
            self.lastProactiveFingerprint = fingerprint
            return decision
        }
        proactiveWatcher.onProactiveDecision = { [weak self] decision in
            guard let self else { return }
            self.pillViewModel.showProactiveNudge(decision, duration: 7.0)
            if self.appState.settings.speakReplies && !self.isDictating && !self.isTurnBusy && !self.speechManager.isSpeaking {
                _ = self.speechManager.speak(decision.message)
            }
        }
    }

    private func toggleAlwaysAlive() {
        var next = appState.settings
        next.alwaysAlive.toggle()
        appState.settings.alwaysAlive = next.alwaysAlive
        pillViewModel.alwaysAliveActive = next.alwaysAlive
        saveSettingsAsync(next, keyPatch: nil)
        if next.alwaysAlive {
            enableAlwaysAliveLoop()
        } else {
            alwaysAliveStarted = false
            audioManager.stopAlwaysAliveLoop()
        }
    }

    private func enableAlwaysAliveLoop() {
        alwaysAliveStarted = true
        pillViewModel.alwaysAliveActive = true
        audioManager.startAlwaysAliveLoop { [weak self] transcript in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appState.showBubbleOnKnot = false
                await self.handleUserTurn(text: transcript, mode: self.appState.currentMode, spokenOutput: self.appState.settings.speakReplies)
            }
        }
        appState.whisperReady = true
    }

    private func startDictation(locked: Bool, viaRightOption: Bool) {
        if speechManager.isSpeaking {
            speechManager.stop()
        }
        cancelThinkingCue()
        doneResetTask?.cancel()
        errorResetTask?.cancel()
        dictationSessionGen &+= 1
        let gen = dictationSessionGen
        isDictating = true
        isDictatingViaRightOption = viaRightOption
        isLockedDictating = locked
        hotkeyManager.syncLockedDictationState(locked)
        audioManager.setAssistantPaused(true)
        pillViewModel.animateRightOptionDictation = viaRightOption
        if viaRightOption || locked {
            pillViewModel.mode = locked ? .handsFree : .pushToTalk
        }
        appState.knotState = .listening

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.audioManager.startDictationCapture()
                guard self.dictationSessionGen == gen, self.isDictating else { return }
                self.appState.whisperReady = true
            } catch {
                guard self.dictationSessionGen == gen else { return }
                self.isDictating = false
                self.isDictatingViaRightOption = false
                self.isLockedDictating = false
                self.hotkeyManager.syncLockedDictationState(false)
                self.pillViewModel.animateRightOptionDictation = false
                self.pillViewModel.triggerErrorFlash()
                self.appState.knotState = .error
                self.appState.bubbleText = "Mic error: \(error.localizedDescription)"
                self.scheduleErrorRecovery()
                self.audioManager.setAssistantPaused(false)
            }
        }
    }

    private func finishDictation() {
        dictationSessionGen &+= 1
        let gen = dictationSessionGen
        isDictating = false
        isDictatingViaRightOption = false
        isLockedDictating = false
        hotkeyManager.syncLockedDictationState(false)
        // Never show a loading/thinking screen on the bottom floating pill; only the 3D Knot shows thinking.
        pillViewModel.finishDictationToIdle()
        appState.knotState = .thinking
        doneResetTask?.cancel()
        errorResetTask?.cancel()

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.audioManager.setAssistantPaused(false) }
            do {
                guard let res = try await self.audioManager.stopDictationAndTranscribe(), !res.text.isEmpty else {
                    if self.dictationSessionGen == gen {
                        self.appState.knotState = .idle
                    }
                    return
                }
                guard self.dictationSessionGen == gen else { return }
                let injected = self.textInjector.injectText(res.text)
                if !injected {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(res.text, forType: .string)
                    self.appState.bubbleText = "Copied dictation: \(res.text)"
                }
                self.appState.knotState = .done
                self.scheduleDoneRecovery()
            } catch {
                if self.dictationSessionGen == gen {
                    self.pillViewModel.triggerErrorFlash()
                    self.appState.knotState = .error
                    self.appState.bubbleText = "Dictation error: \(error.localizedDescription)"
                    self.scheduleErrorRecovery()
                }
            }
        }
    }

    private func cancelDictation() {
        dictationSessionGen &+= 1
        isDictating = false
        isDictatingViaRightOption = false
        isLockedDictating = false
        hotkeyManager.syncLockedDictationState(false)
        audioManager.cancelDictationCapture()
        audioManager.setAssistantPaused(false)
        pillViewModel.finishDictationToIdle()
        appState.knotState = .idle
    }

    private func scheduleThinkingCueIfNeeded() {
        thinkingCueTask?.cancel()
        thinkingCueTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self,
                  !Task.isCancelled,
                  self.appState.knotState == .thinking,
                  !self.isDictating,
                  self.appState.settings.sounds else { return }
            self.speechManager.maybePlayThinkingCue()
        }
    }

    private func cancelThinkingCue() {
        thinkingCueTask?.cancel()
        thinkingCueTask = nil
        speechManager.stopThinkingCue()
    }

    @MainActor
    private final class StreamTurnAccumulator {
        var speechSession: UInt64?
        var streamedText = ""
        var speechBuf = ""
        var enqueuedClauses = 0
    }

    private func handleUserTurn(text: String, mode: String, spokenOutput: Bool) async {
        guard !isTurnBusy else { return }
        isTurnBusy = true
        if appState.settings.provider == "local" {
            userManuallyUnloadedModel = false
        }
        defer {
            isTurnBusy = false
            cancelThinkingCue()
        }

        doneResetTask?.cancel()
        errorResetTask?.cancel()
        appState.knotState = .thinking
        pillViewModel.setIdleUnlessActive()
        scheduleThinkingCueIfNeeded()
        let activeApp = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""

        let acc = StreamTurnAccumulator()

        do {
            let res = try await coreClient.runTurnStream(
                text: text,
                mode: mode,
                spokenOutput: spokenOutput,
                activeApp: activeApp,
                history: recentHistory
            ) { [weak self] chunk in
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if acc.streamedText.isEmpty {
                        self.cancelThinkingCue()
                        if spokenOutput && acc.speechSession == nil {
                            acc.speechSession = self.speechManager.beginStreamingSession()
                        }
                    }
                    acc.streamedText += chunk
                    self.appState.bubbleText = acc.streamedText
                    if spokenOutput, let session = acc.speechSession {
                        acc.speechBuf += chunk
                        let clauses = SpeechOutputManager.popSpeakableClauses(from: &acc.speechBuf, flush: false)
                        for clause in clauses {
                            self.speechManager.enqueueSentence(clause, session: session)
                            acc.enqueuedClauses += 1
                        }
                    }
                }
            }
            cancelThinkingCue()
            if (res["status"] as? String) == "needs_confirmation" {
                if acc.speechSession != nil {
                    speechManager.stop()
                }
                let req = ConfirmationRequest(
                    approvalToken: (res["approval_token"] as? String) ?? "",
                    turnId: (res["turn_id"] as? String) ?? "",
                    toolName: (res["tool_name"] as? String) ?? "action",
                    tier: (res["tier"] as? Int) ?? 2,
                    summary: (res["summary"] as? String) ?? "",
                    reason: (res["reason"] as? String) ?? ""
                )
                appState.pendingConfirmation = req
                appState.knotState = .idle
                pillViewModel.setIdleUnlessActive()
                return
            }

            let reply = (res["reply"] as? String) ?? (acc.streamedText.isEmpty ? "Done." : acc.streamedText)
            appState.bubbleText = reply
            recentHistory.append(["role": "user", "content": text])
            recentHistory.append(["role": "assistant", "content": reply])
            if recentHistory.count > 12 { recentHistory.removeFirst(recentHistory.count - 12) }

            var startedSpeech = false
            if spokenOutput {
                if let session = acc.speechSession {
                    if acc.enqueuedClauses == 0 && acc.streamedText.isEmpty {
                        speechManager.enqueueSentence(reply, session: session)
                    } else {
                        for tail in SpeechOutputManager.popSpeakableClauses(from: &acc.speechBuf, flush: true) {
                            speechManager.enqueueSentence(tail, session: session)
                        }
                    }
                    speechManager.finishStreamingSession(session)
                    startedSpeech = speechManager.isSpeaking
                } else {
                    startedSpeech = speechManager.speak(reply)
                }
            }
            if !startedSpeech {
                appState.knotState = .done
                pillViewModel.setIdleUnlessActive()
                scheduleDoneRecovery()
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let st = try? await self.coreClient.fetchModelStatus(), !self.isUnloadingModel {
                    self.appState.modelStatus = st
                }
                await self.refreshCollectionsOnly()
            }
        } catch {
            if acc.speechSession != nil {
                speechManager.stop()
            }
            cancelThinkingCue()
            appState.bubbleText = error.localizedDescription
            appState.knotState = .error
            pillViewModel.triggerErrorFlash()
            scheduleErrorRecovery()
        }
    }

    private func scheduleDoneRecovery() {
        doneResetTask?.cancel()
        doneResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard let self, self.appState.knotState == .done else { return }
            self.appState.knotState = .idle
        }
    }

    private func scheduleErrorRecovery() {
        errorResetTask?.cancel()
        errorResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.appState.knotState == .error else { return }
            self.appState.knotState = .idle
        }
    }

    private func wireCallbacks() {
        appState.onSubmitPrompt = { [weak self] prompt, mode in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.handleUserTurn(text: prompt, mode: mode, spokenOutput: self.appState.settings.speakReplies)
            }
        }
        appState.onSaveSettings = { [weak self] next, keyPatch, onDone in
            self?.saveSettingsAsync(next, keyPatch: keyPatch, onDone: onDone)
        }
        appState.onTestKey = { [weak self] provider, done in
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let res = try await self.coreClient.testKey(provider: provider)
                    done(res)
                } catch {
                    done(KeyTestResult(ok: false, ms: 0, error: error.localizedDescription))
                }
            }
        }
        appState.onClearKey = { [weak self] provider in
            guard let self else { return }
            self.saveSettingsAsync(self.appState.settings, keyPatch: [provider: ""])
        }
        appState.onEnsureModel = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.userManuallyUnloadedModel = false
                self.hasAutoWarmedLocalModel = true
                try? await self.coreClient.ensureModel()
                if let st = try? await self.coreClient.fetchModelStatus() {
                    self.appState.modelStatus = st
                    if st.downloading {
                        self.scheduleFastDownloadProgressPoll()
                    }
                }
            }
        }
        appState.onUnloadModel = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.userManuallyUnloadedModel = true
                self.hasAutoWarmedLocalModel = true
                self.isUnloadingModel = true
                self.appState.modelStatus?.running = false
                self.appState.modelStatus?.llamaRssMb = 0
                self.appState.modelStatus?.llamaPid = nil
                defer { self.isUnloadingModel = false }
                if let st = try? await self.coreClient.unloadModel() {
                    self.appState.modelStatus = st
                }
                await self.updateMemoryFootprintAsync()
            }
        }
        appState.onSelectProfile = { [weak self] id in
            Task { @MainActor [weak self] in
                try? await self?.coreClient.selectProfile(id: id)
                await self?.refreshAllState()
            }
        }
        appState.onCreateProfile = { [weak self] name, email in
            Task { @MainActor [weak self] in
                try? await self?.coreClient.createProfile(name: name, email: email)
                await self?.refreshAllState()
            }
        }
        appState.onResolveConfirmation = { [weak self] req, approved in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appState.pendingConfirmation = nil
                self.appState.knotState = .thinking
                if approved {
                    self.scheduleThinkingCueIfNeeded()
                }
                defer { self.cancelThinkingCue() }
                do {
                    let res = try await self.coreClient.approveTool(
                        token: req.approvalToken,
                        approved: approved,
                        turnId: req.turnId,
                        mode: self.appState.currentMode,
                        spokenOutput: self.appState.settings.speakReplies
                    )
                    self.cancelThinkingCue()
                    let reply = (res["reply"] as? String) ?? (approved ? "Done." : "Cancelled.")
                    self.appState.bubbleText = reply
                    let startedSpeech = (approved && self.appState.settings.speakReplies) ? self.speechManager.speak(reply) : false
                    if !startedSpeech {
                        self.appState.knotState = .done
                        self.scheduleDoneRecovery()
                    }
                    await self.refreshCollectionsOnly()
                } catch {
                    self.cancelThinkingCue()
                    self.appState.bubbleText = error.localizedDescription
                    self.appState.knotState = .error
                    self.scheduleErrorRecovery()
                }
            }
        }
        appState.onAddMemory = { [weak self] fact in
            Task { @MainActor [weak self] in
                try? await self?.coreClient.addMemory(fact)
                await self?.refreshCollectionsOnly()
            }
        }
        appState.onDeleteMemory = { [weak self] id in
            Task { @MainActor [weak self] in
                try? await self?.coreClient.deleteMemory(id)
                await self?.refreshCollectionsOnly()
            }
        }
        appState.onAddReminder = { [weak self] title, due in
            Task { @MainActor [weak self] in
                try? await self?.coreClient.addReminder(title: title, dueAt: due)
                await self?.refreshCollectionsOnly()
            }
        }
        appState.onDeleteReminder = { [weak self] id in
            Task { @MainActor [weak self] in
                try? await self?.coreClient.deleteReminder(id)
                await self?.refreshCollectionsOnly()
            }
        }
        appState.onClearDiary = { [weak self] in
            Task { @MainActor [weak self] in
                try? await self?.coreClient.clearDiary()
                await self?.refreshCollectionsOnly()
            }
        }
        appState.onAddFolder = { [weak self] path in
            Task { @MainActor [weak self] in
                try? await self?.coreClient.addFolder(path)
                await self?.refreshCollectionsOnly()
            }
        }
        appState.onDeleteFolder = { [weak self] id in
            Task { @MainActor [weak self] in
                try? await self?.coreClient.deleteFolder(id)
                await self?.refreshCollectionsOnly()
            }
        }
        appState.onListFiles = { [weak self] path, done in
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    done(try await self.coreClient.listDirectory(path), nil)
                } catch {
                    done([], error.localizedDescription)
                }
            }
        }
        appState.onSearchFiles = { [weak self] query, root, done in
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    done(try await self.coreClient.searchFiles(query: query, root: root), nil)
                } catch {
                    done([], error.localizedDescription)
                }
            }
        }
        appState.onReadFile = { [weak self] path, done in
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    done(try await self.coreClient.readFile(path), nil)
                } catch {
                    done("", error.localizedDescription)
                }
            }
        }
        appState.onOpenPath = { path in
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        appState.onInterruptSpeech = { [weak self] in
            self?.speechManager.stop()
            self?.appState.knotState = .idle
            self?.pillViewModel.setIdleUnlessActive()
        }
        appState.onTestVoice = { [weak self] in
            self?.speechManager.speak("Hi! I'm Dash, running natively on your Mac.")
        }
        appState.onToggleAlwaysAlive = { [weak self] in
            self?.toggleAlwaysAlive()
        }
        appState.onOpenSettingsWindow = { [weak self] in
            self?.dashboardController?.showAndFocus()
        }
        appState.onFocusQuickAsk = { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.knotOverlay?.makeKeyAndOrderFront(nil)
        }
        appState.onRefreshAll = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.refreshAllState()
            }
        }
        appState.onRequestPermission = { [weak self] kind, settingsUrl in
            self?.handlePermissionRequest(kind: kind, settingsUrl: settingsUrl)
        }
    }

    private func handlePermissionRequest(kind: String, settingsUrl: String) {
        switch kind {
        case "screen":
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
            }
            if let u = URL(string: settingsUrl) {
                NSWorkspace.shared.open(u)
            }
        case "accessibility":
            if !AXIsProcessTrusted() {
                _ = hotkeyManager.start(promptAccessibility: true)
            }
            if let u = URL(string: settingsUrl) {
                NSWorkspace.shared.open(u)
            }
        case "mic":
            let st = AVCaptureDevice.authorizationStatus(for: .audio)
            if st == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    DispatchQueue.main.async {
                        self?.refreshPermissionBadges()
                    }
                }
            } else if let u = URL(string: settingsUrl) {
                NSWorkspace.shared.open(u)
            }
        default:
            if let u = URL(string: settingsUrl) {
                NSWorkspace.shared.open(u)
            }
        }
        refreshPermissionBadges()
    }

    private func saveSettingsAsync(_ next: AppSettings, keyPatch: [String: String]?, onDone: (() -> Void)? = nil) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let saved = try? await self.coreClient.saveSettings(next, apiKeysPatch: keyPatch) {
                self.applySyncedSettings(saved)
            }
            onDone?()
        }
    }

    private func applySyncedSettings(_ saved: AppSettings) {
        let wasAlwaysAlive = appState.settings.alwaysAlive
        let wasIslandMode = appState.settings.islandMode
        let oldVoice = appState.settings.voiceName
        appState.settings = saved
        UserDefaults.standard.set(saved.hideDockIcon, forKey: Self.hideDockDefaultsKey)
        NSApp.setActivationPolicy(saved.hideDockIcon ? .accessory : .regular)
        proactiveWatcher.updateCooldown(TimeInterval(saved.proactiveIntervalSec))
        speechManager.preferredVoiceName = saved.voiceName
        if oldVoice != saved.voiceName {
            speechManager.prewarmThinkingPhrasesIfNeeded()
        }
        pillViewModel.alwaysAliveActive = saved.alwaysAlive
        if wasIslandMode != saved.islandMode {
            knotOverlay?.reposition()
        }
        if saved.alwaysAlive {
            if (!alwaysAliveStarted || !wasAlwaysAlive) && !isDictating {
                enableAlwaysAliveLoop()
            }
        } else {
            alwaysAliveStarted = false
            audioManager.stopAlwaysAliveLoop()
        }
        if saved.provider == "local" {
            autoEnsureLocalModelIfNeeded()
        }
    }

    private func refreshAllState() async {
        async let settingsTask = try? coreClient.fetchSettings()
        async let statusTask = try? coreClient.fetchModelStatus()
        async let profilesTask = try? coreClient.fetchProfiles()
        if let s = await settingsTask {
            applySyncedSettings(s)
        }
        if let st = await statusTask {
            appState.modelStatus = st
        }
        if let profs = await profilesTask {
            appState.profiles = profs
        }
        await refreshCollectionsOnly()
        await updateMemoryFootprintAsync()
    }

    private func refreshCollectionsOnly() async {
        async let memoriesTask = try? coreClient.fetchItems("/v1/memory", as: MemoryItem.self)
        async let historyTask = try? coreClient.fetchItems("/v1/history", as: HistoryItem.self)
        async let diaryTask = try? coreClient.fetchItems("/v1/diary", as: DiaryEntry.self)
        async let remindersTask = try? coreClient.fetchItems("/v1/reminders", as: ReminderItem.self)
        async let activityTask = try? coreClient.fetchItems("/v1/activity", as: ActivityEntry.self)
        async let foldersTask = try? coreClient.fetchItems("/v1/folders", as: FolderItem.self)

        appState.memories = await memoriesTask ?? appState.memories
        appState.history = await historyTask ?? appState.history
        appState.diary = await diaryTask ?? appState.diary
        appState.reminders = await remindersTask ?? appState.reminders
        appState.activity = await activityTask ?? appState.activity
        appState.folders = await foldersTask ?? appState.folders
    }

    private func refreshPermissionBadges() {
        appState.accessibilityGranted = AXIsProcessTrusted()
        appState.micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        appState.screenRecordingGranted = CGPreflightScreenCaptureAccess()
        if appState.accessibilityGranted && !hotkeyManager.isTapInstalled {
            _ = hotkeyManager.start(promptAccessibility: false)
        }
    }

    private func updateMemoryFootprintAsync() async {
        let appMb = Self.currentAppPhysFootprintMb()
        let pyPid = pythonProcess?.isRunning == true ? pythonProcess!.processIdentifier : 0
        let rustPid = rustProcess?.isRunning == true ? rustProcess!.processIdentifier : 0
        let llamaPid = Int32(appState.modelStatus?.llamaPid ?? 0)
        let fallbackLlama = appState.modelStatus?.rssMb ?? 0

        let childMb = await Task.detached(priority: .utility) { () -> UInt64 in
            let py = pyPid > 0 ? (Self.readPhysFootprintMb(pid: pyPid) ?? Self.readProcessRssMb(pid: pyPid)) : 0
            let rust = rustPid > 0 ? (Self.readPhysFootprintMb(pid: rustPid) ?? 0) : 0
            let llama: UInt64 = if llamaPid > 0 {
                Self.readPhysFootprintMb(pid: llamaPid) ?? Self.readProcessRssMb(pid: llamaPid)
            } else {
                fallbackLlama
            }
            return py + rust + llama
        }.value

        let total = appMb + childMb
        appState.totalMemoryMb = total
        if total > 3950 && !isDictating && !isTurnBusy {
            Task { @MainActor [weak self] in
                await self?.audioManager.unloadWhisperIfIdle(minIdleSec: 10.0)
            }
        }
    }

    nonisolated static func currentAppPhysFootprintMb() -> UInt64 {
        var vmInfo = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS, vmInfo.phys_footprint > 0 else { return 0 }
        return UInt64(vmInfo.phys_footprint) / (1024 * 1024)
    }

    nonisolated static func readPhysFootprintMb(pid: Int32) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard rc == 0 else { return nil }
        return UInt64(info.ri_phys_footprint) / (1024 * 1024)
    }

    private nonisolated static func readProcessRssMb(pid: Int32) -> UInt64 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-o", "rss=", "-p", "\(pid)"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return 0 }
        proc.waitUntilExit()
        let txt = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
        return (UInt64(txt) ?? 0) / 1024
    }
}
