import AppKit
import CoreGraphics
import Darwin
import Foundation
import ScreenCaptureKit
import Vision

struct ScreenOCRPayload: Codable {
    var ok: Bool
    var permissionDenied: Bool = false
    var activeApp: String = ""
    var windowTitle: String = ""
    var text: String = ""
    var error: String = ""

    enum CodingKeys: String, CodingKey {
        case ok
        case permissionDenied = "permission_denied"
        case activeApp = "active_app"
        case windowTitle = "window_title"
        case text
        case error
    }
}

final class ScreenCaptureOCRService: @unchecked Sendable {
    static let maxOCRChars = 8000

    private let socketPath: String
    private let ipcToken: String
    private let queue = DispatchQueue(label: "com.dash.screen.ocr", qos: .userInitiated, attributes: .concurrent)
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var hasPromptedScreenPermission = false
    private var cachedLastNonDashApp: String = ""

    init(dataDir: URL, ipcToken: String) {
        let preferred = dataDir.appendingPathComponent("ocr.sock").path
        if preferred.utf8.count < 96 {
            self.socketPath = preferred
        } else {
            self.socketPath = "/tmp/dash-ocr-\(ProcessInfo.processInfo.processIdentifier).sock"
        }
        self.ipcToken = ipcToken
    }

    var socketPathValue: String { socketPath }

    func updateLastNonDashApp(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "Dash" else { return }
        stateLock.withLock {
            cachedLastNonDashApp = trimmed
        }
    }

    func start() {
        stop()
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count <= maxLen else {
            Darwin.close(fd)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, ch) in bytes.enumerated() {
                raw[idx] = UInt8(bitPattern: ch)
            }
        }

        let bindOk = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindOk == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            return
        }
        chmod(socketPath, 0o600)
        listenFD = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            while true {
                let clientFD = Darwin.accept(fd, nil, nil)
                if clientFD < 0 { break }
                var one: Int32 = 1
                _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                self.queue.async {
                    self.handleClient(clientFD)
                }
            }
        }
        var flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            flags |= O_NONBLOCK
            _ = fcntl(fd, F_SETFL, flags)
        }
        acceptSource = src
        src.resume()
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
        unlink(socketPath)
    }

    deinit {
        stop()
    }

    private func handleClient(_ clientFD: Int32) {
        defer { Darwin.close(clientFD) }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var reqData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while reqData.count < 32_768 {
            let n = Darwin.read(clientFD, &buf, buf.count)
            if n <= 0 { break }
            reqData.append(buf, count: n)
            if buf[0..<n].contains(0x0A) { break }
        }

        let responsePayload: ScreenOCRPayload
        if let lineData = reqData.split(separator: 0x0A, maxSplits: 1).first,
           let obj = try? JSONSerialization.jsonObject(with: Data(lineData)) as? [String: Any],
           let supplied = obj["token"] as? String,
           Self.constantTimeEqual(supplied, ipcToken) {
            let promptIfMissing = (obj["prompt"] as? Bool) ?? true
            let sem = DispatchSemaphore(value: 0)
            var captured = ScreenOCRPayload(ok: false, error: "Screen OCR failed.")
            Task {
                captured = await self.captureAndOCR(promptIfMissing: promptIfMissing)
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 30)
            responsePayload = captured
        } else {
            responsePayload = ScreenOCRPayload(ok: false, error: "Unauthorized screen OCR IPC request.")
        }

        guard let encoded = try? JSONEncoder().encode(responsePayload) else { return }
        var out = encoded
        out.append(0x0A)
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < out.count {
                let n = Darwin.write(clientFD, base.advanced(by: sent), out.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(ab, bb) {
            diff |= x ^ y
        }
        return diff == 0
    }

    func frontmostTargetInfo() -> (app: String, title: String, visibleList: [String]) {
        let fallbackApp = stateLock.withLock { cachedLastNonDashApp }
        var topApp = ""
        var topTitle = ""
        var visibleList: [String] = []
        let skipOwners: Set<String> = ["Dash", "Dock", "WindowServer", "Control Center", "Notification Center", "Spotlight", "Wallpaper"]

        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for win in list {
                let layer = (win[kCGWindowLayer as String] as? Int) ?? 0
                guard layer == 0 else { continue }
                guard let owner = (win[kCGWindowOwnerName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !owner.isEmpty,
                      !skipOwners.contains(owner) else { continue }
                if let boundsDict = win[kCGWindowBounds as String] as? NSDictionary,
                   let rect = CGRect(dictionaryRepresentation: boundsDict),
                   (rect.width < 80 || rect.height < 80) {
                    continue
                }
                let title = (win[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if topApp.isEmpty {
                    topApp = owner
                    topTitle = title
                }
                let entry = title.isEmpty ? owner : "\(owner) — \(title)"
                if !visibleList.contains(entry) && visibleList.count < 4 {
                    visibleList.append(entry)
                }
            }
        }

        if topApp.isEmpty {
            topApp = fallbackApp
        }
        return (topApp, topTitle, visibleList)
    }

    func captureAndOCR(promptIfMissing: Bool) async -> ScreenOCRPayload {
        let info = frontmostTargetInfo()

        if !CGPreflightScreenCaptureAccess() {
            if promptIfMissing {
                let shouldPrompt = stateLock.withLock { () -> Bool in
                    if hasPromptedScreenPermission { return false }
                    hasPromptedScreenPermission = true
                    return true
                }
                if shouldPrompt {
                    await MainActor.run {
                        _ = CGRequestScreenCaptureAccess()
                    }
                }
            }
            return ScreenOCRPayload(
                ok: false,
                permissionDenied: true,
                activeApp: info.app,
                windowTitle: info.title,
                text: "",
                error: "Screen Recording permission is not active for this Dash build. Open System Settings -> Privacy & Security -> Screen Recording, toggle Dash OFF and back ON, then ask again."
            )
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                return ScreenOCRPayload(
                    ok: false,
                    activeApp: info.app,
                    windowTitle: info.title,
                    text: "",
                    error: "No active display available for screen capture."
                )
            }

            let myPid = ProcessInfo.processInfo.processIdentifier
            let excludedOverlayWindows = content.windows.filter { win in
                win.owningApplication?.processID == myPid && win.title != "Dash"
            }
            let filter = SCContentFilter(display: display, excludingWindows: excludedOverlayWindows)
            let cfg = SCStreamConfiguration()
            let targetW = max(1, min(display.width, 1920))
            let targetH = max(1, Int((Double(display.height) * Double(targetW) / Double(max(1, display.width))).rounded()))
            cfg.width = targetW
            cfg.height = targetH
            cfg.showsCursor = false

            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let lines = try await recognizeText(cgImage: cgImage)

            var headerParts: [String] = []
            if !info.app.isEmpty {
                headerParts.append("Frontmost App: \(info.app)")
            }
            if !info.title.isEmpty {
                headerParts.append("Window: \(info.title)")
            }
            if !info.visibleList.isEmpty {
                headerParts.append("Visible Windows: \(info.visibleList.joined(separator: "; "))")
            }

            let ocrBody = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if ocrBody.isEmpty {
                return ScreenOCRPayload(
                    ok: false,
                    activeApp: info.app,
                    windowTitle: info.title,
                    text: "",
                    error: "Screen capture succeeded but Vision OCR found no readable text on screen."
                )
            }
            let prefix = headerParts.isEmpty ? "" : headerParts.joined(separator: " | ") + "\n---\n"
            let combined = String((prefix + ocrBody).prefix(Self.maxOCRChars))
            return ScreenOCRPayload(
                ok: true,
                permissionDenied: false,
                activeApp: info.app,
                windowTitle: info.title,
                text: combined,
                error: ""
            )
        } catch {
            let desc = error.localizedDescription
            let lower = desc.lowercased()
            let isPerm = lower.contains("declined") || lower.contains("permission") || lower.contains("not authorized") || lower.contains("tcc")
            return ScreenOCRPayload(
                ok: false,
                permissionDenied: isPerm,
                activeApp: info.app,
                windowTitle: info.title,
                text: "",
                error: isPerm
                    ? "macOS blocked screen capture (\(desc)). Open System Settings -> Privacy & Security -> Screen Recording and toggle Dash OFF and back ON."
                    : "Native screen capture failed: \(desc)"
            )
        }
    }

    private func recognizeText(cgImage: CGImage) async throws -> [String] {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                var extracted: [String] = []
                var visionError: Error?
                let req = VNRecognizeTextRequest { request, err in
                    if let err {
                        visionError = err
                        return
                    }
                    guard let obs = request.results as? [VNRecognizedTextObservation] else { return }
                    for item in obs {
                        if let top = item.topCandidates(1).first {
                            extracted.append(top.string)
                        }
                    }
                }
                // Use .fast without ANE accurate compile overhead: extracts UI text in ~0.15s instead of triggering 50s ANECompilerService cold stalls.
                req.recognitionLevel = .fast
                req.usesLanguageCorrection = false

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([req])
                    if let visionError {
                        cont.resume(throwing: visionError)
                    } else {
                        cont.resume(returning: extracted)
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}
