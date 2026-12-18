import Foundation

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// A problem that retrying cannot fix (the server said no, or a file is missing).
struct FatalFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// The server forgot this upload (for example it was cleaned up): start it again from the beginning.
private struct UploadSlotGone: Error {}

/// A hiccup worth retrying (dropped connection, server busy).
private struct Transient: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private actor ByteCounter {
    private var total: Int64
    init(_ start: Int64) { total = start }
    func add(_ n: Int64) -> Int64 { total += n; return total }
}

enum Server {
    /// Many small requests, so every one stays far below Cloudflare's 100 MB request limit (a whole 4K take
    /// in one request was answered "413").
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 6 * 3600
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    // MARK: - Low level

    /// One request. Returns the HTTP status and the JSON object of the reply (empty when there is none).
    private static func call(_ server: URL, _ path: String, method: String = "POST",
                             query: [URLQueryItem] = [], json: [String: Any]? = nil,
                             body: Data? = nil, timeout: TimeInterval = 60) async throws -> (Int, [String: Any]) {
        guard var parts = URLComponents(url: server.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw FatalFailure("Bad server address.")
        }
        if !query.isEmpty { parts.queryItems = query }
        guard let url = parts.url else { throw FatalFailure("Bad server address.") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        let data: Data
        let response: URLResponse
        if let body {
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            (data, response) = try await session.upload(for: request, from: body)
        } else {
            if let json {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: json)
            }
            (data, response) = try await session.data(for: request)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return (code, object)
    }

    private static func message(_ object: [String: Any], _ code: Int) -> String {
        (object["error"] as? String) ?? "Server error \(code)"
    }

    /// 5xx, timeouts and "slow down" can be retried; any other 4xx is a real answer.
    private static func retryable(_ code: Int) -> Bool {
        code == 0 || code >= 500 || code == 408 || code == 429
    }

    private static func lanes(_ reply: [String: Any]) -> Int {
        let start = (reply["startLanes"] as? Int) ?? 1
        let top = (reply["maxLanes"] as? Int) ?? start
        return max(1, min(max(start, top), 4))
    }

    private static func clipID(_ reply: [String: Any]) -> String? {
        (reply["clips"] as? [[String: Any]])?.first?["id"] as? String
    }

    // MARK: - Chunked upload (same protocol as the CutAI web app)

    /// Uploads one take in 2 MB pieces, several at a time, resuming whatever already arrived.
    /// - Parameters:
    ///   - deferProxy: true when several takes will be stitched afterwards (no preview work per take).
    ///   - startPipeline: start Auto-Cut on the server as soon as the take is in (single take).
    ///   - uploadID: a slot from an earlier attempt, to resume it.
    ///   - progress: bytes of this file that have arrived so far.
    /// - Returns: the clip ID on the server.
    static func uploadTake(server: URL, file: URL, deferProxy: Bool, startPipeline: Bool, autoExport: Bool,
                           uploadID: String?,
                           onUploadID: @escaping (String) async -> Void,
                           progress: @escaping @Sendable (Int64) -> Void) async throws -> String {
        let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard size > 0 else { throw FatalFailure("A take file is missing or empty.") }

        var uid = uploadID
        var round = 0
        var lastDone: Int64 = -1
        while true {
            try Task.checkCancellation()
            do {
                var chunkSize: Int64 = 0
                var have = Set<Int64>()
                var laneCount = 2

                if let existing = uid {
                    let (code, status) = try await call(server, "api/upload/status/\(existing)", method: "GET", timeout: 30)
                    if code == 200 {
                        if let result = status["result"] as? [String: Any], let id = clipID(result) { return id }
                        if status["completing"] as? Bool == true {
                            try await Task.sleep(nanoseconds: 3_000_000_000)
                            continue
                        }
                        chunkSize = Int64((status["chunkSize"] as? Int) ?? 0)
                        have = Set((status["offsets"] as? [Int] ?? []).map { Int64($0) })
                        laneCount = lanes(status)
                    } else if code == 404 {
                        uid = nil
                    } else if retryable(code) {
                        throw Transient(message(status, code))
                    } else {
                        throw FatalFailure(message(status, code))
                    }
                }

                if uid == nil {
                    let (code, reply) = try await call(server, "api/upload/init",
                                                       json: ["name": file.lastPathComponent, "size": size], timeout: 30)
                    guard code == 200, let id = reply["uploadId"] as? String, let cs = reply["chunkSize"] as? Int else {
                        if retryable(code) { throw Transient(message(reply, code)) }
                        throw FatalFailure(message(reply, code))
                    }
                    uid = id
                    await onUploadID(id)
                    chunkSize = Int64(cs)
                    have = []
                    laneCount = lanes(reply)
                }
                guard let activeID = uid, chunkSize > 0 else { throw Transient("No upload slot.") }

                let arrived = try await sendPieces(server: server, uid: activeID, file: file, size: size,
                                                   chunkSize: chunkSize, have: have, lanes: laneCount, progress: progress)
                if arrived > lastDone { round = 0 }    // it is moving: connection hiccups do not count against us
                lastDone = arrived

                let (code, reply) = try await call(server, "api/upload/complete/\(activeID)", json: [
                    "defer_proxy": deferProxy,
                    "auto_pipeline": startPipeline,
                    "auto_export": autoExport,
                    "opts": [String: Any]()
                ], timeout: 300)
                if code == 200 {
                    if let id = clipID(reply) { return id }
                    throw FatalFailure("CutAI did not accept the take.")
                }
                if code == 404 { uid = nil; throw Transient("Upload slot was reset.") }
                if code == 409 || retryable(code) { throw Transient(message(reply, code)) }
                throw FatalFailure(message(reply, code))
            } catch is CancellationError {
                throw CancellationError()
            } catch let fatal as FatalFailure {
                throw fatal
            } catch is UploadSlotGone {
                uid = nil
                round += 1
            } catch {
                round += 1
                if round >= 10 {
                    throw Failure("Connection problem: \(error.localizedDescription)")
                }
                try await Task.sleep(nanoseconds: UInt64(min(round, 5)) * 1_000_000_000)
            }
        }
    }

    /// Sends every piece that has not arrived yet, `lanes` at a time. Returns total bytes that have arrived.
    private static func sendPieces(server: URL, uid: String, file: URL, size: Int64, chunkSize: Int64,
                                   have: Set<Int64>, lanes: Int,
                                   progress: @escaping @Sendable (Int64) -> Void) async throws -> Int64 {
        var todo: [Int64] = []
        var already: Int64 = 0
        var offset: Int64 = 0
        while offset < size {
            if have.contains(offset) { already += min(chunkSize, size - offset) } else { todo.append(offset) }
            offset += chunkSize
        }
        progress(already)
        if todo.isEmpty { return size }
        let counter = ByteCounter(already)

        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = todo.makeIterator()
            func launch() {
                guard let off = next.next() else { return }
                group.addTask {
                    let length = min(chunkSize, size - off)
                    try await Server.sendPiece(server: server, uid: uid, file: file, offset: off, length: length)
                    progress(await counter.add(length))
                }
            }
            for _ in 0..<max(1, lanes) { launch() }
            while try await group.next() != nil { launch() }
        }
        return size
    }

    private static func sendPiece(server: URL, uid: String, file: URL, offset: Int64, length: Int64) async throws {
        var attempt = 0
        while true {
            attempt += 1
            try Task.checkCancellation()
            do {
                // Read inside the loop so only a few pieces (2 MB each) are in memory at any time.
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(offset))
                let data = try handle.read(upToCount: Int(length)) ?? Data()
                guard Int64(data.count) == length else { throw FatalFailure("This iPhone could not read the saved take.") }

                let (code, reply) = try await call(server, "api/upload/chunk/\(uid)",
                                                   query: [URLQueryItem(name: "offset", value: String(offset))],
                                                   body: data, timeout: 90)
                if code == 200 { return }
                if code == 404 { throw UploadSlotGone() }
                if retryable(code) { throw Transient(message(reply, code)) }
                if code == 400 { throw Transient(message(reply, code)) }   // a truncated piece: send it again
                throw FatalFailure(message(reply, code))
            } catch let fatal as FatalFailure {
                throw fatal
            } catch is UploadSlotGone {
                throw UploadSlotGone()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt >= 4 { throw error }
                try await Task.sleep(nanoseconds: UInt64(300_000_000 * (1 << (attempt - 1))))
            }
        }
    }

    // MARK: - Parent video (take group)

    /// Creates the parent "Recording" item on the server, exactly like the CutAI web app does before it
    /// uploads camera takes. Every take is attached to it, and the join then replaces it with the stitched
    /// parent video.
    static func createTakeGroup(server: URL) async throws -> String {
        var attempt = 0
        while true {
            attempt += 1
            do {
                let (code, reply) = try await call(server, "api/take-group", timeout: 30)
                if code == 200, let group = reply["group"] as? [String: Any], let id = group["id"] as? String { return id }
                if retryable(code) { throw Transient(message(reply, code)) }
                throw FatalFailure(message(reply, code))
            } catch let fatal as FatalFailure {
                throw fatal
            } catch {
                if attempt >= 4 { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            }
        }
    }

    /// Puts one uploaded take under the parent, with the number it has in the order you arranged.
    /// Returns false when the parent is gone (the stitch then simply makes a new parent by itself).
    static func attachTake(server: URL, group: String, clip: String, number: Int) async throws -> Bool {
        var attempt = 0
        while true {
            attempt += 1
            do {
                let (code, reply) = try await call(server, "api/take-group/\(group)/attach",
                                                   json: ["clip_id": clip, "take_number": number], timeout: 30)
                if code == 200 { return true }
                if code == 404 || code == 409 { return false }
                if retryable(code) { throw Transient(message(reply, code)) }
                throw FatalFailure(message(reply, code))
            } catch let fatal as FatalFailure {
                throw fatal
            } catch {
                if attempt >= 4 { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            }
        }
    }

    // MARK: - Stitching

    /// Asks the server to join the takes in the given order. It runs as a server job, so this returns as
    /// soon as the job has started.
    /// - Parameters:
    ///   - autoPipeline: true = "Submit & Cut" (Auto-Cut runs on the joined video, with export when
    ///     `autoExport` is on). false = "Stitch & save to phone" (only the join; no Auto-Cut).
    static func startCombine(server: URL, ids: [String], autoPipeline: Bool, autoExport: Bool) async throws -> String {
        var attempt = 0
        while true {
            attempt += 1
            do {
                let (code, reply) = try await call(server, "api/combine", json: [
                    "ids": ids, "opts": [String: Any](), "auto_pipeline": autoPipeline,
                    "auto_export": autoPipeline && autoExport, "delete_takes": false
                ], timeout: 60)
                if code == 200, let job = reply["job"] as? String { return job }
                if retryable(code) { throw Transient(message(reply, code)) }
                throw FatalFailure((reply["error"] as? String) ?? "CutAI did not start stitching your takes.")
            } catch let fatal as FatalFailure {
                throw fatal
            } catch {
                if attempt >= 4 { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            }
        }
    }

    /// The joined video, as reported by a finished stitch job.
    struct Stitched {
        let id: String
        let name: String
        let size: Int64
    }

    /// Waits until a stitch job (started with `autoPipeline: false`) has produced the joined video.
    /// `onTick` gets the server's own progress text. Network hiccups are ridden out; only a job that the
    /// server reports as failed (or that it no longer knows) stops the wait.
    static func waitForStitch(server: URL, job: String, onTick: @escaping @Sendable (Int, String) -> Void) async throws -> Stitched {
        var misses = 0
        while true {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 1_000_000_000)
            var code = 0
            var reply: [String: Any] = [:]
            do {
                (code, reply) = try await call(server, "api/job/\(job)", method: "GET", timeout: 20)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                misses += 1
                if misses >= 60 { throw Failure("Lost the connection while the server was joining your takes.") }
                continue
            }
            guard code == 200 else {
                misses += 1
                if misses >= 60 { throw Failure(message(reply, code)) }
                continue
            }
            misses = 0
            let status = reply["status"] as? String ?? ""
            let progress = (reply["progress"] as? Int) ?? Int((reply["progress"] as? Double) ?? 0)
            let text = reply["msg"] as? String ?? ""
            if status == "done" {
                guard let meta = reply["meta"] as? [String: Any], let id = meta["id"] as? String else {
                    throw FatalFailure("The server finished, but did not return the joined video.")
                }
                let name = (meta["name"] as? String) ?? "Stitched video"
                let size = (meta["size"] as? NSNumber)?.int64Value ?? 0
                return Stitched(id: id, name: name, size: size)
            }
            if status == "error" {
                if text == "Unknown job" { throw FatalFailure("The server no longer knows this stitch job.") }
                throw FatalFailure(text.isEmpty ? "The server could not join the takes." : text)
            }
            onTick(progress, text)
        }
    }

    // MARK: - Save to phone

    /// Downloads the joined (uncut) video from the server into `destination`, in 4 MB ranged pieces so
    /// a dropped connection only costs one piece. Starts over when `destination` is empty.
    static func downloadStitched(server: URL, id: String, to destination: URL, expectedSize: Int64,
                                 progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: destination.path) { fm.createFile(atPath: destination.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var have = Int64((try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        var total = expectedSize
        let piece: Int64 = 4 * 1024 * 1024
        var failures = 0
        try handle.seek(toOffset: UInt64(have))

        while total == 0 || have < total {
            try Task.checkCancellation()
            do {
                let url = server.appendingPathComponent("api/source_file/\(id)")
                var request = URLRequest(url: url, timeoutInterval: 90)
                request.setValue("bytes=\(have)-\(have + piece - 1)", forHTTPHeaderField: "Range")
                let (data, response) = try await session.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if code == 416 { break }                                   // nothing left to read
                guard code == 206 || code == 200 else {
                    if retryable(code) { throw Transient("Server error \(code)") }
                    throw FatalFailure("Server error \(code) while downloading the joined video.")
                }
                if code == 200 {
                    // The server ignored the range and sent the whole file; take it as it is.
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    try handle.write(contentsOf: data)
                    have = Int64(data.count)
                    total = have
                    progress(have, total)
                    break
                }
                if let range = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"),
                   let slash = range.lastIndex(of: "/"), let whole = Int64(range[range.index(after: slash)...]) {
                    total = whole
                }
                try handle.write(contentsOf: data)
                have += Int64(data.count)
                failures = 0
                progress(have, max(total, have))
                if data.isEmpty { break }
            } catch let fatal as FatalFailure {
                throw fatal
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures += 1
                if failures >= 8 { throw Failure("Connection problem while downloading: \(error.localizedDescription)") }
                try await Task.sleep(nanoseconds: UInt64(min(failures, 5)) * 1_000_000_000)
            }
        }
        guard have > 0 else { throw Failure("The joined video came back empty.") }
        if total > 0 && have < total { throw Failure("The joined video download was cut short.") }
    }
}
