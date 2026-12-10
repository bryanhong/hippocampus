import Foundation

// Prototype, until the menu-bar app exists:
//
//   Hippocampus [check-postgres]       start the bundled Postgres under
//                                      Application Support, check pgvector,
//                                      an HNSW index and the English parser,
//                                      stop it
//   Hippocampus serve-embeddings [--port N] [--model PATH]
//                                      serve Ollama's /api/embed on
//                                      127.0.0.1 (default port 11435) from
//                                      the bundled model, until stopped

func say(_ s: String) {
    FileHandle.standardOutput.write(Data((s + "\n").utf8))
}

func option(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let bundle = Bundle.main.bundleURL
let command = CommandLine.arguments.dropFirst().first ?? "check-postgres"

switch command {
case "check-postgres":
    checkPostgres()
case "serve-embeddings":
    serveEmbeddings()
default:
    say("unknown command \(command); use check-postgres or serve-embeddings")
    exit(2)
}

func checkPostgres() {
    let home = bundle.appending(path: "Contents/Postgres", directoryHint: .isDirectory)
    do {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        // A test name, so nothing here collides with the real app's data.
        let name = ProcessInfo.processInfo.environment["HIPPOCAMPUS_DATA_NAME"] ?? "hippocampus-test"
        let pg = Postgres(home: home, root: support.appending(path: name, directoryHint: .isDirectory))
        say("bundle: \(bundle.path(percentEncoded: false))")
        say("data:   \(pg.data.path(percentEncoded: false))")
        say("socket: \(pg.socketPath) (\(pg.socketPath.utf8.count) of 103 bytes)")
        let created = try pg.initIfNeeded()
        say(created ? "initdb: created a new cluster" : "initdb: cluster already there")
        let t = Date()
        let server = try pg.start()
        say(String(format: "start:  ready in %.2f s (pid %d)", Date().timeIntervalSince(t), server.processIdentifier))
        defer { pg.stop(server) }
        let checks = [
            ("version", "select version()"),
            ("pgvector", "create extension if not exists vector; select extversion from pg_extension where extname = 'vector'"),
            ("distance", "select '[1,2,3]'::vector <=> '[1,2,4]'"),
            ("hnsw", "create temp table t (v vector(3)); create index on t using hnsw (v vector_cosine_ops); insert into t values ('[1,2,3]'), ('[3,2,1]'); select count(*) from t"),
            ("parser", "select to_tsvector('english', 'db1.example.com runs postgres 16.16 from /etc/postgresql')"),
        ]
        for (label, q) in checks {
            let out = try pg.sql(q).split(separator: "\n").last.map(String.init) ?? ""
            say("\(label): \(out)")
        }
        pg.stop(server)
        say("stop:   clean (exit \(server.terminationStatus))")
    } catch {
        say("FAILED: \(error)")
        exit(1)
    }
}

func serveEmbeddings() {
    let port = UInt16(option("--port") ?? "11435") ?? 11435
    let model = option("--model")
        ?? bundle.appending(path: "Contents/Resources/model/embeddinggemma-300m.gguf").path(percentEncoded: false)
    do {
        let t = Date()
        let embedder = try Embedder(modelPath: model)
        say(String(format: "model:  loaded in %.2f s, %d dimensions", Date().timeIntervalSince(t), embedder.dimensions))
        let server = try EmbedServer(embedder: embedder, port: port)
        server.start { error in
            if let error {
                say("FAILED: \(error)")
                exit(1)
            }
            say("listening on 127.0.0.1:\(port)")
        }
        withExtendedLifetime(server) { dispatchMain() }
    } catch {
        say("FAILED: \(error)")
        exit(1)
    }
}
