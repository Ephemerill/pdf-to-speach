import Foundation
import os

private let elog = Logger(subsystem: "com.narrate.app", category: "engine")

/// Talks to the bundled Python engine (`engine/narrate_engine.py`) over JSON lines on stdin/stdout.
/// One request → optional `progress` events → one `result` or `error`, matched by `id`.
final class Engine: @unchecked Sendable {
    struct Failure: LocalizedError {
        let message: String
        let cancelled: Bool
        var errorDescription: String? { message }
    }

    typealias JSON = [String: Any]
    typealias Progress = (JSON) -> Void

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSON, Error>] = [:]
    private var progress: [Int: Progress] = [:]
    /// Written by the termination handler on a background thread, so only touched under `lock`.
    private var running = false
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    /// Requests are written to the engine's stdin here, in order. A narrate request carries the whole
    /// book (a megabyte or more) and a pipe holds 64 KB: written on the main thread, it stalled the UI
    /// until the engine had read it all — and forever if the engine had hung.
    private let writer = DispatchQueue(label: "com.narrate.engine.stdin")

    /// Called (off the main thread) when the process dies unexpectedly.
    var onExit: ((Int32) -> Void)?

    func start(python: URL, script: URL, modelDir: URL, log: URL) throws {
        process.executableURL = python
        process.arguments = [script.path]
        var env = ProcessInfo.processInfo.environment
        env["NARRATE_MODEL_DIR"] = modelDir.path
        env["PYTHONNOUSERSITE"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["ORT_DISABLE_TELEMETRY"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        FileManager.default.createFile(atPath: log.path, contents: nil)
        process.standardError = try FileHandle(forWritingTo: log)
        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            elog.error("engine exited with status \(p.terminationStatus)")
            self.lock.lock(); self.running = false; self.lock.unlock()
            self.failAll("The narration engine stopped unexpectedly (exit \(p.terminationStatus)).")
            self.onExit?(p.terminationStatus)
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            self?.consume(data)
        }
        // Set before launching: a process that dies at once runs the termination handler, and that
        // must be what's left in `running`.
        lock.lock(); running = true; lock.unlock()
        do { try process.run() } catch { lock.lock(); running = false; lock.unlock(); throw error }
        // A write after the engine died must fail with EPIPE, not kill the app with SIGPIPE (the app
        // also ignores SIGPIPE at launch; this holds for this descriptor whatever else changes that).
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        elog.info("engine started pid=\(self.process.processIdentifier)")
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    /// An id for a request that's about to be made, so it can be cancelled by id before it has even
    /// been sent (`call(…, id:)`).
    func reserveID() -> Int {
        lock.lock(); defer { lock.unlock() }
        let id = nextID; nextID += 1
        return id
    }

    /// Send a request and wait for its result.
    func call(_ op: String, _ args: JSON = [:], id reserved: Int? = nil, progress: Progress? = nil) async throws -> JSON {
        var req = args
        req["op"] = op
        return try await withCheckedThrowingContinuation { cont in
            lock.lock()
            guard running else {
                lock.unlock()
                cont.resume(throwing: Failure(message: "The narration engine isn't running.", cancelled: false))
                return
            }
            let id: Int
            if let reserved { id = reserved } else { id = nextID; nextID += 1 }
            req["id"] = id
            pending[id] = cont
            if let progress { self.progress[id] = progress }
            lock.unlock()
            let line: Data
            do { line = try Self.line(req) } catch { fail(id, op, error); return }
            writer.async { [self] in
                do { try write(line) } catch { fail(id, op, error) }
            }
        }
    }

    /// Ask the engine to abort whatever job is running (fire and forget).
    func cancelCurrent() { send("cancel") }

    /// Fire-and-forget request; the reply is ignored. A dead engine is logged, never thrown or crashed on.
    func send(_ op: String, _ args: JSON = [:]) {
        lock.lock()
        guard running else { lock.unlock(); elog.error("\(op, privacy: .public) not sent: the engine isn't running"); return }
        let id = nextID; nextID += 1
        lock.unlock()
        var req = args
        req["id"] = id; req["op"] = op
        guard let line = try? Self.line(req) else { elog.error("\(op, privacy: .public) not sent: unencodable"); return }
        writer.async { [self] in
            do { try write(line) } catch { elog.error("\(op, privacy: .public) not sent: \(error.localizedDescription, privacy: .public)") }
        }
    }

    private static func line(_ req: JSON) throws -> Data {
        var line = try JSONSerialization.data(withJSONObject: req)
        line.append(0x0A)
        return line
    }

    /// On `writer` only. Once the engine is gone this throws (EPIPE) instead of writing.
    private func write(_ line: Data) throws {
        guard isRunning else { throw Failure(message: "The narration engine isn't running.", cancelled: false) }
        do { try input.fileHandleForWriting.write(contentsOf: line) } catch {
            throw Failure(message: "Couldn't reach the narration engine (\(error.localizedDescription)).", cancelled: false)
        }
    }

    /// A request that never reached the engine. `failAll` may have answered it already (the engine died
    /// meanwhile); whichever takes it out of `pending` resumes it, so it's resumed exactly once.
    private func fail(_ id: Int, _ op: String, _ error: Error) {
        lock.lock()
        let cont = pending.removeValue(forKey: id)
        progress[id] = nil
        lock.unlock()
        elog.error("\(op, privacy: .public) not sent: \(error.localizedDescription, privacy: .public)")
        cont?.resume(throwing: error)
    }

    // MARK: - stdout parsing

    private func consume(_ data: Data) {
        lock.lock()
        // Only the new bytes can hold a newline: a finished book's result is one multi-megabyte line
        // arriving 64 KB at a time, and rescanning the whole buffer per read was quadratic.
        let searchFrom = buffer.count
        buffer.append(data)
        var lines: [Data] = []
        var lineStart = 0
        buffer.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = searchFrom
            while i < bytes.count {
                if bytes[i] == 0x0A {
                    lines.append(Data(bytes[lineStart..<i]))
                    lineStart = i + 1
                }
                i += 1
            }
        }
        if lineStart > 0 { buffer = buffer.subdata(in: buffer.startIndex.advanced(by: lineStart)..<buffer.endIndex) }
        lock.unlock()
        for line in lines { handle(line) }
    }

    private func handle(_ line: Data) {
        guard let msg = try? JSONSerialization.jsonObject(with: line) as? JSON, let id = msg["id"] as? Int else {
            elog.error("unparseable engine line: \(String(decoding: line.prefix(200), as: UTF8.self), privacy: .public)")
            return
        }
        if msg["event"] != nil {                       // progress / plan / chunk: streamed to the caller
            lock.lock(); let cb = progress[id]; lock.unlock()
            cb?(msg)
            return
        }
        lock.lock()
        let cont = pending.removeValue(forKey: id)
        progress[id] = nil
        lock.unlock()
        guard let cont else { return }
        if let err = msg["error"] as? String {
            cont.resume(throwing: Failure(message: err, cancelled: msg["cancelled"] as? Bool ?? false))
        } else {
            cont.resume(returning: msg["result"] as? JSON ?? [:])
        }
    }

    private func failAll(_ message: String) {
        lock.lock()
        let conts = pending; pending = [:]; progress = [:]
        lock.unlock()
        for (_, c) in conts { c.resume(throwing: Failure(message: message, cancelled: false)) }
    }
}
