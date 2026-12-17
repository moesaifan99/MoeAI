import Foundation

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

enum Server {
    static func json(_ server: URL, _ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: server.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try check(await URLSession.shared.data(for: request))
    }

    static func get(_ server: URL, _ path: String) async throws -> [String: Any] {
        var request = URLRequest(url: server.appendingPathComponent(path))
        request.httpMethod = "GET"
        return try check(await URLSession.shared.data(for: request))
    }

    static func upload(_ server: URL, _ file: URL) async throws -> String {
        let boundary = UUID().uuidString
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(boundary)
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: temp) }
        let out = try FileHandle(forWritingTo: temp)
        let source = try FileHandle(forReadingFrom: file)
        try out.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"files\"; filename=\"\(file.lastPathComponent)\"\r\nContent-Type: video/quicktime\r\n\r\n".utf8))
        while let piece = try source.read(upToCount: 1 << 20), !piece.isEmpty {
            try out.write(contentsOf: piece)
        }
        try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        try out.close()
        var request = URLRequest(url: server.appendingPathComponent("api/upload"), timeoutInterval: 900)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let reply = try check(await URLSession.shared.upload(for: request, fromFile: temp))
        guard let id = (reply["clips"] as? [[String: Any]])?.first?["id"] as? String else {
            throw Failure((reply["errors"] as? [String])?.first ?? "The server did not accept the take.")
        }
        return id
    }

    private static func check(_ result: (Data, URLResponse)) throws -> [String: Any] {
        let code = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
        let object = (try? JSONSerialization.jsonObject(with: result.0)) as? [String: Any]
        guard code == 200, let object else {
            throw Failure(object?["error"] as? String ?? "Server error \(code)")
        }
        return object
    }
}
