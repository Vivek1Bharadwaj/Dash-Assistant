import Foundation
import Security

private final class LocalPinnedTLSDelegate: NSObject, URLSessionDelegate {
    private let certData: Data?

    init(certPath: URL) {
        if let pem = try? String(contentsOf: certPath, encoding: .utf8) {
            let clean = pem
                .replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
                .replacingOccurrences(of: "-----END CERTIFICATE-----", with: "")
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            self.certData = Data(base64Encoded: clean)
        } else {
            self.certData = nil
        }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let pinned = certData else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
           let serverLeaf = chain.first,
           (SecCertificateCopyData(serverLeaf) as Data) == pinned {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}

final class CoreClient {
    let dataDir: URL
    let rustPort: Int
    let pythonPort: Int
    let ipcToken: String

    private lazy var certPath: URL = dataDir.appendingPathComponent("tls/cert.pem")
    private var sessionStorage: URLSession?
    private let lock = NSLock()

    init(dataDir: URL, rustPort: Int = 18422, pythonPort: Int = 18421, ipcToken: String) {
        self.dataDir = dataDir
        self.rustPort = rustPort
        self.pythonPort = pythonPort
        self.ipcToken = ipcToken
    }

    private func session() -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = sessionStorage {
            return existing
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 180
        let s = URLSession(configuration: cfg, delegate: LocalPinnedTLSDelegate(certPath: certPath), delegateQueue: nil)
        sessionStorage = s
        return s
    }

    func resetSession() {
        lock.lock()
        sessionStorage?.invalidateAndCancel()
        sessionStorage = nil
        lock.unlock()
    }

    private func makeRequest(port: Int, path: String, method: String = "GET", body: Data? = nil, useTLS: Bool = true) -> URLRequest {
        let scheme = useTLS && FileManager.default.fileExists(atPath: certPath.path) ? "https" : "http"
        let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(path)")!
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !ipcToken.isEmpty {
            req.setValue(ipcToken, forHTTPHeaderField: "X-IPC-Token")
        }
        req.httpBody = body
        return req
    }

    private func send(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, resp) = try await session().data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode >= 400 {
            let msg = Self.extractErrorMessage(from: data, statusCode: http.statusCode)
            throw NSError(domain: "CoreClient", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return (data, http)
    }

    private static func extractErrorMessage(from data: Data, statusCode: Int) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errObj = obj["error"] as? [String: Any], let m = errObj["message"] as? String, !m.isEmpty {
                return m
            }
            if let errStr = obj["error"] as? String, !errStr.isEmpty {
                return errStr
            }
            if let detail = obj["detail"] as? String, !detail.isEmpty {
                return detail
            }
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "HTTP \(statusCode)" : raw
    }

    func healthRust() async -> Bool {
        let req = makeRequest(port: rustPort, path: "/health")
        return (try? await send(req)) != nil
    }

    func healthPython() async -> Bool {
        let req = makeRequest(port: pythonPort, path: "/health")
        return (try? await send(req)) != nil
    }

    func fetchSettings() async throws -> AppSettings {
        let (data, _) = try await send(makeRequest(port: rustPort, path: "/v1/settings"))
        return try JSONDecoder().decode(AppSettings.self, from: data)
    }

    func saveSettings(_ settings: AppSettings, apiKeysPatch: [String: String]? = nil) async throws -> AppSettings {
        var modelsDict: [String: [String: String]] = [:]
        for (k, v) in settings.models {
            modelsDict[k] = ["fast": v.fast, "smart": v.smart]
        }
        var payload: [String: Any] = [
            "provider": settings.provider,
            "smart": settings.smart,
            "always_alive": settings.alwaysAlive,
            "speak_replies": settings.speakReplies,
            "hands_enabled": settings.handsEnabled,
            "island_mode": settings.islandMode,
            "notch_mode": settings.notchMode,
            "hide_from_capture": settings.hideFromCapture,
            "hide_dock_icon": settings.hideDockIcon,
            "sounds": settings.sounds,
            "proactive": settings.proactive,
            "proactive_interval_sec": settings.proactiveIntervalSec,
            "diary_enabled": settings.diaryEnabled,
            "local_context_size": settings.localContextSize,
            "unload_local_when_cloud": settings.unloadLocalWhenCloud,
            "knot_corner": settings.knotCorner,
            "voice_name": settings.voiceName,
            "google_account_email": settings.googleAccountEmail,
            "models": modelsDict,
        ]
        if let apiKeysPatch, !apiKeysPatch.isEmpty {
            payload["api_keys"] = apiKeysPatch
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, _) = try await send(makeRequest(port: rustPort, path: "/v1/settings", method: "PATCH", body: body))
        return try JSONDecoder().decode(AppSettings.self, from: data)
    }

    func testKey(provider: String) async throws -> KeyTestResult {
        let body = try JSONSerialization.data(withJSONObject: ["provider": provider])
        let (data, _) = try await send(makeRequest(port: rustPort, path: "/v1/keys/test", method: "POST", body: body))
        return try JSONDecoder().decode(KeyTestResult.self, from: data)
    }

    func fetchModelStatus() async throws -> ModelStatus {
        let (data, _) = try await send(makeRequest(port: rustPort, path: "/v1/model/status"))
        return try JSONDecoder().decode(ModelStatus.self, from: data)
    }

    func ensureModel() async throws {
        _ = try await send(makeRequest(port: rustPort, path: "/v1/model/ensure", method: "POST", body: Data("{}".utf8)))
    }

    func unloadModel() async throws -> ModelStatus {
        let (data, _) = try await send(makeRequest(port: rustPort, path: "/v1/model/unload", method: "POST", body: Data("{}".utf8)))
        return try JSONDecoder().decode(ModelStatus.self, from: data)
    }

    func fetchProfiles() async throws -> [ProfileRecord] {
        let (data, _) = try await send(makeRequest(port: rustPort, path: "/v1/profiles"))
        return try JSONDecoder().decode([ProfileRecord].self, from: data)
    }

    func selectProfile(id: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["profile_id": id])
        _ = try await send(makeRequest(port: rustPort, path: "/v1/profiles/select", method: "POST", body: body))
    }

    func createProfile(name: String, email: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["name": name, "email": email])
        _ = try await send(makeRequest(port: rustPort, path: "/v1/profiles", method: "POST", body: body))
    }

    func fetchItems<T: Decodable>(_ path: String, as type: T.Type) async throws -> [T] {
        let (data, _) = try await send(makeRequest(port: rustPort, path: path))
        return try JSONDecoder().decode([T].self, from: data)
    }

    func addMemory(_ fact: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["key": "note", "value": fact, "source": "user"])
        _ = try await send(makeRequest(port: rustPort, path: "/v1/memory", method: "POST", body: body))
    }

    func deleteMemory(_ id: String) async throws {
        _ = try await send(makeRequest(port: rustPort, path: "/v1/memory/\(id)", method: "DELETE"))
    }

    func addReminder(title: String, dueAt: String) async throws {
        let dueMs = Int64(Date().timeIntervalSince1970 * 1000) + 3600_000
        let body = try JSONSerialization.data(withJSONObject: ["kind": "task", "title": dueAt.isEmpty ? title : "\(title) (\(dueAt))", "due_epoch_ms": dueMs])
        _ = try await send(makeRequest(port: rustPort, path: "/v1/reminders", method: "POST", body: body))
    }

    func deleteReminder(_ id: String) async throws {
        _ = try await send(makeRequest(port: rustPort, path: "/v1/reminders/\(id)", method: "DELETE"))
    }

    func clearDiary() async throws {
        _ = try await send(makeRequest(port: rustPort, path: "/v1/diary", method: "DELETE"))
    }

    func addFolder(_ path: String) async throws {
        let url = URL(fileURLWithPath: path)
        let body = try JSONSerialization.data(withJSONObject: ["path": path, "label": url.lastPathComponent])
        _ = try await send(makeRequest(port: rustPort, path: "/v1/folders", method: "POST", body: body))
        let pyBody = try JSONSerialization.data(withJSONObject: ["path": path])
        _ = try? await send(makeRequest(port: pythonPort, path: "/memory/index_folder", method: "POST", body: pyBody))
    }

    func deleteFolder(_ id: String) async throws {
        _ = try await send(makeRequest(port: rustPort, path: "/v1/folders/\(id)", method: "DELETE"))
    }

    func listDirectory(_ path: String) async throws -> [FsEntry] {
        let body = try JSONSerialization.data(withJSONObject: ["path": path, "limit": 100])
        let (data, _) = try await send(makeRequest(port: rustPort, path: "/v1/fs/list", method: "POST", body: body))
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let arr = try JSONSerialization.data(withJSONObject: obj?["entries"] ?? [])
        return try JSONDecoder().decode([FsEntry].self, from: arr)
    }

    func searchFiles(query: String, root: String = "~") async throws -> [FsEntry] {
        let body = try JSONSerialization.data(withJSONObject: ["query": query, "root": root, "max_results": 40])
        let (data, _) = try await send(makeRequest(port: rustPort, path: "/v1/fs/search", method: "POST", body: body))
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let arr = try JSONSerialization.data(withJSONObject: obj?["entries"] ?? [])
        return try JSONDecoder().decode([FsEntry].self, from: arr)
    }

    func readFile(_ path: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [
            "tool_name": "read_file",
            "args": ["path": path, "max_bytes": 24000]
        ])
        let (data, _) = try await send(makeRequest(port: pythonPort, path: "/tools/execute", method: "POST", body: body))
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let decision = obj?["decision"] as? String, decision == "BLOCK" {
            throw NSError(domain: "CoreClient", code: 403, userInfo: [NSLocalizedDescriptionKey: (obj?["reason"] as? String) ?? "Blocked"])
        }
        let result = obj?["result"] as? [String: Any]
        return (result?["content"] as? String) ?? (result?["note"] as? String) ?? ""
    }

    func runTurn(
        text: String,
        mode: String,
        spokenOutput: Bool,
        activeApp: String,
        history: [[String: String]] = []
    ) async throws -> [String: Any] {
        let payload: [String: Any] = [
            "text": text,
            "mode": mode,
            "spoken_output": spokenOutput,
            "active_app": activeApp,
            "history": history,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, _) = try await send(makeRequest(port: pythonPort, path: "/turn", method: "POST", body: body))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func runTurnStream(
        text: String,
        mode: String,
        spokenOutput: Bool,
        activeApp: String,
        history: [[String: String]] = [],
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> [String: Any] {
        let payload: [String: Any] = [
            "text": text,
            "mode": mode,
            "spoken_output": spokenOutput,
            "active_app": activeApp,
            "history": history,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let req = makeRequest(port: pythonPort, path: "/turn/stream", method: "POST", body: body)
        let (bytes, resp) = try await session().bytes(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode >= 400 {
            var errData = Data()
            for try await b in bytes { errData.append(b) }
            let msg = Self.extractErrorMessage(from: errData, statusCode: http.statusCode)
            throw NSError(domain: "CoreClient", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        var finalPayload: [String: Any] = [:]
        for try await line in bytes.lines {
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let kind = obj["type"] as? String else {
                continue
            }
            if kind == "delta", let chunk = obj["text"] as? String, !chunk.isEmpty {
                await onDelta(chunk)
            } else if kind == "error" {
                let code = (obj["status_code"] as? Int) ?? 502
                let detail = (obj["detail"] as? String) ?? "Turn failed"
                throw NSError(domain: "CoreClient", code: code, userInfo: [NSLocalizedDescriptionKey: detail])
            } else if kind == "done", let res = obj["payload"] as? [String: Any] {
                finalPayload = res
            }
        }
        return finalPayload
    }

    func approveTool(token: String, approved: Bool, turnId: String, mode: String, spokenOutput: Bool) async throws -> [String: Any] {
        let payload: [String: Any] = [
            "approval_token": token,
            "approved": approved,
            "turn_id": turnId,
            "mode": mode,
            "spoken_output": spokenOutput,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, _) = try await send(makeRequest(port: pythonPort, path: "/tools/approve", method: "POST", body: body))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func evaluateProactive(activeApp: String, windowTitle: String, ocrText: String) async throws -> ProactiveDecision {
        let payload: [String: Any] = [
            "active_app": activeApp,
            "window_title": windowTitle,
            "ocr_text": ocrText,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, _) = try await send(makeRequest(port: pythonPort, path: "/proactive/evaluate", method: "POST", body: body))
        return try JSONDecoder().decode(ProactiveDecision.self, from: data)
    }
}
