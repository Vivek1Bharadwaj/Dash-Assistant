import Darwin
import Foundation

final class HandsController {
    private let binaryURL: URL?

    init(binaryURL: URL?) {
        self.binaryURL = binaryURL
    }

    var isAvailable: Bool {
        guard let url = binaryURL else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    func runCommand(_ op: String, params: [String: Any] = [:]) async -> (ok: Bool, output: String) {
        guard let bin = binaryURL, FileManager.default.isExecutableFile(atPath: bin.path) else {
            return (false, "dash-hands helper binary not available.")
        }
        var payload: [String: Any] = params
        payload["id"] = 1
        payload["op"] = op
        guard let reqData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return (false, "Failed to serialize dash-hands command.")
        }
        var stdinBytes = reqData
        stdinBytes.append(0x0A)

        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = bin
                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                let done = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in done.signal() }

                do {
                    try proc.run()
                    try inPipe.fileHandleForWriting.write(contentsOf: stdinBytes)
                    try? inPipe.fileHandleForWriting.close()
                    if done.wait(timeout: .now() + 8.0) == .timedOut {
                        proc.terminate()
                        usleep(100_000)
                        if proc.isRunning { Darwin.kill(proc.processIdentifier, SIGKILL) }
                        cont.resume(returning: (false, "dash-hands timed out"))
                        return
                    }
                    let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    let lines = out
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let lastLine = lines.last ?? err.trimmingCharacters(in: .whitespacesAndNewlines)
                    let ok = proc.terminationStatus == 0 && lastLine.contains("\"ok\":true")
                    cont.resume(returning: (ok, lastLine))
                } catch {
                    try? inPipe.fileHandleForWriting.close()
                    cont.resume(returning: (false, error.localizedDescription))
                }
            }
        }
    }
}
