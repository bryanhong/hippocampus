import Foundation

// Prototype: prove the bundled Postgres and pgvector run from inside a
// signed app, with their data in Application Support. Prints what it finds
// and exits; the menu-bar app comes later.

func say(_ s: String) {
    FileHandle.standardOutput.write(Data((s + "\n").utf8))
}

let bundle = Bundle.main.bundleURL
let home = bundle.appending(path: "Contents/Postgres", directoryHint: .isDirectory)
let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true)
// A test name, so nothing here collides with the real app's data.
let name = ProcessInfo.processInfo.environment["HIPPOCAMPUS_DATA_NAME"] ?? "hippocampus-test"
let pg = Postgres(home: home, root: support.appending(path: name, directoryHint: .isDirectory))

do {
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
