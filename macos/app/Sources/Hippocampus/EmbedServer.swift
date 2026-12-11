import Foundation
import Network

/// The slice of Ollama's HTTP API the hippocampus server uses, so it can
/// embed through the app without changing:
///
///   POST /api/embed   {"model", "input": text or [texts]} -> {"model", "embeddings"}
///   GET  /api/tags    the model and its build digest, which the server
///                     checks against the build it pins
///   GET  /            "Ollama is running", as a liveness check
///
/// It listens on 127.0.0.1 only. One request per connection; requests are
/// handled one at a time, on one queue, which also owns the Embedder.
final class EmbedServer {
    /// The model's name and Ollama build digest. The vectors match that
    /// build's (ModelStore.swift), so the server keeps the vectors
    /// it already stored under it.
    static let modelName = "embeddinggemma:300m"
    static let modelDigest = "85462619ee721b466c5927d109d4cb765861907d5417b9109caebc4e614679f1"
    static let acceptedNames: Set = ["embeddinggemma", "embeddinggemma:latest", "embeddinggemma:300m"]
    static let maxBody = 64 << 20

    private var embedder: Embedder?
    private let listener: NWListener
    private let queue = DispatchQueue(label: "hippocampus.embed")

    init(embedder: Embedder, port: UInt16) throws {
        self.embedder = embedder
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params)
    }

    /// Stops listening, waits for a request in progress, and unloads the
    /// model. Call it before the process exits: llama.cpp's Metal backend
    /// aborts if it's torn down with a model still loaded.
    func shutdown() {
        listener.cancel()
        queue.sync { embedder = nil }
    }

    /// start(), waiting until it's listening or has failed.
    func startAndWait() throws {
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        start { error in
            failure = error
            done.signal()
        }
        done.wait()
        if let failure { throw failure }
    }

    func start(ready: @escaping (Error?) -> Void) {
        var reported = false
        listener.stateUpdateHandler = { state in
            guard !reported else { return }
            switch state {
            case .ready: reported = true; ready(nil)
            case .failed(let e): reported = true; ready(e)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.serve(conn) }
        listener.start(queue: queue)
    }

    private func serve(_ conn: NWConnection) {
        conn.start(queue: queue)
        read(conn, Data())
    }

    private func read(_ conn: NWConnection, _ buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Request(buffer) {
                self.respond(conn, self.handle(request))
            } else if error != nil || done {
                conn.cancel()
            } else if buffer.count > Self.maxBody {
                self.respond(conn, Response(status: 413, json: ["error": "request too large"]))
            } else {
                self.read(conn, buffer)
            }
        }
    }

    private func respond(_ conn: NWConnection, _ r: Response) {
        conn.send(content: r.bytes, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func handle(_ r: Request) -> Response {
        switch (r.method, r.path) {
        case ("GET", "/"), ("HEAD", "/"):
            return Response(status: 200, text: "Ollama is running")
        case ("GET", "/api/tags"):
            return Response(status: 200, json: ["models": [[
                "name": Self.modelName, "model": Self.modelName, "digest": Self.modelDigest,
            ]]])
        case ("POST", "/api/embed"):
            guard let body = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any] else {
                return Response(status: 400, json: ["error": "the body isn't a JSON object"])
            }
            let name = body["model"] as? String ?? ""
            guard Self.acceptedNames.contains(name) else {
                return Response(status: 404, json: ["error": "model \"\(name)\" not found"])
            }
            let inputs: [String]
            if let one = body["input"] as? String {
                inputs = [one]
            } else if let many = body["input"] as? [String] {
                inputs = many
            } else {
                return Response(status: 400, json: ["error": "input is a string or a list of strings"])
            }
            guard let embedder else {
                return Response(status: 500, json: ["error": "shutting down"])
            }
            let t = Date()
            do {
                let vectors = try embedder.embed(inputs)
                let ns = Int(Date().timeIntervalSince(t) * 1e9)
                return Response(status: 200, json: ["model": name, "embeddings": vectors,
                                                    "total_duration": ns])
            } catch {
                return Response(status: 500, json: ["error": "\(error)"])
            }
        default:
            return Response(status: 404, json: ["error": "not found"])
        }
    }
}

/// A complete HTTP/1.1 request, or nil while more bytes are needed.
private struct Request {
    let method: String
    let path: String
    let body: Data

    init?(_ data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var length = 0
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyStart = end.upperBound
        guard data.count - bodyStart >= length else { return nil }
        method = String(first[0])
        path = String(first[1].split(separator: "?")[0])
        body = data[bodyStart..<(bodyStart + length)]
    }
}

private struct Response {
    let status: Int
    let type: String
    let body: Data

    init(status: Int, json: Any) {
        self.status = status
        type = "application/json; charset=utf-8"
        body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
    }

    init(status: Int, text: String) {
        self.status = status
        type = "text/plain; charset=utf-8"
        body = Data(text.utf8)
    }

    var bytes: Data {
        let reason = [200: "OK", 400: "Bad Request", 404: "Not Found", 413: "Payload Too Large",
                      500: "Internal Server Error"][status] ?? "Error"
        var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}
