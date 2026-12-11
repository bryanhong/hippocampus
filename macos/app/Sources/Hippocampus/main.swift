import Foundation

// With no command (opened from Finder or at login) it's the menu-bar app.
// The commands are for building and testing:
//
//   Hippocampus check-postgres         start the bundled Postgres under
//                                      Application Support, check pgvector,
//                                      an HNSW index and the English parser,
//                                      stop it
//   Hippocampus fetch-model [--from FILE]
//                                      put the embedding model in
//                                      Application Support: from FILE, a
//                                      local Ollama's copy, or a download
//   Hippocampus serve-embeddings [--port N] [--model PATH]
//                                      serve Ollama's /api/embed on
//                                      127.0.0.1 (default port 11435) from
//                                      that model, until stopped
//   Hippocampus setup [--folder DIR]... [--no-allow] [--remove-docker]
//                                      first run without the window: checks,
//                                      folders (or a Docker install moved
//                                      in, with its own), start everything,
//                                      set up Claude Code, stop
//   Hippocampus run-stack [--claude-dir DIR] [--port N] [--interval S]
//                                      everything: Postgres, embeddings,
//                                      the Python server and collector,
//                                      until Ctrl-C

func say(_ s: String) {
    FileHandle.standardOutput.write(Data((s + "\n").utf8))
}

func option(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let bundle = Bundle.main.bundleURL
// Declared before the commands run: top-level code runs in order, and a
// global declared below the switch wouldn't exist yet when it's used.
var signalSources: [DispatchSourceSignal] = []
// Older macOS passes a -psn_ argument to apps it opens; it isn't a command.
let command = CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("-psn") })

/// ~/Library/Application Support/hippocampus, or another name for tests
/// (HIPPOCAMPUS_DATA_NAME), so they never touch the real data.
func supportRoot() throws -> URL {
    let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
    let name = ProcessInfo.processInfo.environment["HIPPOCAMPUS_DATA_NAME"] ?? "hippocampus"
    return support.appending(path: name, directoryHint: .isDirectory)
}

/// Before 0.6.0 the app kept its data under "hippocampus-test". If that's
/// there and set up, and the real folder isn't, it becomes the real one:
/// the folder is renamed, the keychain token moves to the new account, and
/// Claude Code's plugin is set up again, since its marketplace path was
/// inside the old folder. Tests name the old folder with
/// HIPPOCAMPUS_LEGACY_NAME; without it this only runs for the real folder.
func moveLegacyData() {
    let env = ProcessInfo.processInfo.environment
    guard let root = try? supportRoot(),
          env["HIPPOCAMPUS_DATA_NAME"] == nil || env["HIPPOCAMPUS_LEGACY_NAME"] != nil else { return }
    let old = root.deletingLastPathComponent().appending(path: env["HIPPOCAMPUS_LEGACY_NAME"] ?? "hippocampus-test",
                                                         directoryHint: .isDirectory)
    let fm = FileManager.default
    guard !fm.fileExists(atPath: root.path(percentEncoded: false)),
          fm.fileExists(atPath: old.appending(path: "setup.json").path(percentEncoded: false)) else { return }
    Postgres(home: bundle.appending(path: "Contents/Postgres", directoryHint: .isDirectory), root: old).stopLeftover()
    do {
        try fm.moveItem(at: old, to: root)
        try Token.move(from: old.lastPathComponent, to: root)
        let setup = Setup(bundle: bundle, root: root)
        let choices = setup.load()
        if choices.done, let claude = setup.checks().claude {
            _ = try setup.installPlugin(claude: claude, url: "http://127.0.0.1:\(Stack.Settings().port)",
                                        token: try Token.get(root: root), allowTools: choices.allowTools)
        }
        say("moved \(old.lastPathComponent) to \(root.lastPathComponent)")
    } catch {
        say("couldn't move \(old.lastPathComponent) to \(root.lastPathComponent): \(error)")
    }
}

func modelStore() throws -> ModelStore {
    ModelStore(dir: try supportRoot().appending(path: "models", directoryHint: .isDirectory))
}

if command == nil || command == "run-stack" || command == "setup" {
    moveLegacyData()
}

switch command {
case nil:
    HippocampusApp.main()
case "check-postgres":
    checkPostgres()
case "fetch-model":
    fetchModel()
case "serve-embeddings":
    serveEmbeddings()
case "run-stack":
    runStack()
case "setup":
    setupCommand()
case "token":
    // For tests and troubleshooting: the server's token, from the keychain.
    do { say(try Token.get(root: try supportRoot())) } catch { say("FAILED: \(error)"); exit(1) }
case "remove-docker":
    // What Settings' Remove the Docker Install… does, for tests.
    let done = DispatchSemaphore(value: 0)
    Task { @MainActor in
        do {
            try await AppModel().removeDocker { say("remove: \($0)") }
        } catch {
            say("FAILED: \(error)")
        }
        done.signal()
    }
    while done.wait(timeout: .now() + 0.1) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
case "delete-token":
    // For tests: removes this data folder's token from the keychain.
    if let root = try? supportRoot() { Token.delete(root: root) }
default:
    say("unknown command \(command!); use check-postgres, fetch-model, serve-embeddings, run-stack, setup, token or delete-token")
    exit(2)
}

func checkPostgres() {
    let home = bundle.appending(path: "Contents/Postgres", directoryHint: .isDirectory)
    do {
        let pg = Postgres(home: home, root: try supportRoot())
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

func fetchModel() {
    let from = option("--from").map { URL(fileURLWithPath: $0) }
    let t = Date()
    var last = -1
    let done = DispatchSemaphore(value: 0)
    Task {
        do {
            let store = try modelStore()
            let path = try await store.ensure(from: from) { stage in
                switch stage {
                case .checking(let what): say("checking \(what)")
                case .relabeling: say("relabeling for llama.cpp")
                case .downloading(let d, let total):
                    let pct = total > 0 ? Int(d * 100 / total) : 0
                    if pct / 10 != last / 10 {
                        last = pct
                        say("downloading \(pct)% (\(d >> 20) of \(total >> 20) MB)")
                    }
                }
            }
            say(String(format: "model:  %@ (%.1f s)", path.path(percentEncoded: false), Date().timeIntervalSince(t)))
        } catch {
            say("FAILED: \(error)")
            exit(1)
        }
        done.signal()
    }
    done.wait()
}

func serveEmbeddings() {
    let port = UInt16(option("--port") ?? "11435") ?? 11435
    do {
        let store = try modelStore()
        guard let model = option("--model") ?? (store.isReady ? store.model.path(percentEncoded: false) : nil) else {
            say("FAILED: no model yet; run fetch-model first")
            exit(1)
        }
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

func runStack() {
    var settings = Stack.Settings()
    if let d = option("--claude-dir") { settings.claudeDir = URL(fileURLWithPath: d) }
    if let p = option("--port").flatMap(UInt16.init) { settings.port = p }
    if let i = option("--interval").flatMap(Int.init) { settings.interval = i }
    do {
        let store = try modelStore()
        guard store.isReady else {
            say("FAILED: no model yet; run fetch-model first")
            exit(1)
        }
        // The server holds the only reference, so shutdown() frees the model.
        let embeds = try EmbedServer(embedder: try Embedder(modelPath: store.model.path(percentEncoded: false)),
                                     port: settings.embedPort)
        let ready = DispatchSemaphore(value: 0)
        var failed: Error?
        embeds.start { error in failed = error; ready.signal() }
        ready.wait()
        if let failed { throw failed }
        say("embeddings: listening on 127.0.0.1:\(settings.embedPort)")

        let stack = Stack(bundle: bundle, root: try supportRoot(), settings: settings)
        try stack.start()
        say("server: http://127.0.0.1:\(settings.port)/mcp (token in \(stack.root.appending(path: "token").path(percentEncoded: false)))")

        // Ctrl-C or a TERM: stop everything in order, then exit.
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                say("stopping")
                stack.stop()
                embeds.shutdown()
                say("stopped")
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
        withExtendedLifetime(embeds) { dispatchMain() }
    } catch {
        say("FAILED: \(error)")
        exit(1)
    }
}

func setupCommand() {
    var folders: [String] = []
    var args = CommandLine.arguments.dropFirst(2).makeIterator()
    while let a = args.next() {
        if a == "--folder", let f = args.next() {
            let p = URL(fileURLWithPath: f).standardizedFileURL.path(percentEncoded: false)
            folders.append(p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p)
        }
    }
    let allow = !CommandLine.arguments.contains("--no-allow")
    var settings = Stack.Settings()
    if let d = ProcessInfo.processInfo.environment["HIPPOCAMPUS_CLAUDE_DIR"] { settings.claudeDir = URL(fileURLWithPath: d) }
    do {
        let root = try supportRoot()
        let setup = Setup(bundle: bundle, root: root)
        let c = setup.checks()
        say("claude: \(c.claude ?? "not found") \(c.claudeVersion ?? "")")
        say("command line tools: \(c.commandLineTools ? "yes" : "no")")
        guard let claude = c.claude else {
            say("FAILED: Claude Code isn't installed")
            exit(1)
        }
        if let docker = setup.dockerInstall(c) {
            say("docker install: \(docker.dir) (project \(docker.project)), moving it in")
            moveCommand(docker, claude: claude, settings: settings)
            return
        }
        var choices = setup.load()
        choices.folders = folders
        choices.allowTools = allow
        try setup.save(choices)
        try setup.applyFolders(folders)
        say("folders: \(folders.isEmpty ? "none" : folders.joined(separator: ", "))")

        let store = try modelStore()
        guard store.isReady else {
            say("FAILED: no model yet; run fetch-model first")
            exit(1)
        }
        let embeds = try EmbedServer(embedder: try Embedder(modelPath: store.model.path(percentEncoded: false)),
                                     port: settings.embedPort)
        try embeds.startAndWait()
        let stack = Stack(bundle: bundle, root: root, settings: settings)
        try stack.start()
        defer {
            stack.stop()
            embeds.shutdown()
        }
        for step in try setup.installPlugin(claude: claude, url: "http://127.0.0.1:\(settings.port)",
                                            token: try stack.token(), allowTools: allow) {
            say("claude code: \(step)")
        }
        choices.done = true
        try setup.save(choices)
        say("set up")
    } catch {
        say("FAILED: \(error)")
        exit(1)
    }
}

/// setup's path when a Docker install is here: the same steps as the
/// window's Move and Set Up, through AppModel, then stop.
func moveCommand(_ docker: DockerInstall, claude: String, settings: Stack.Settings) {
    let removeAfter = CommandLine.arguments.contains("--remove-docker")
    let done = DispatchSemaphore(value: 0)
    Task { @MainActor in
        let model = AppModel()
        do {
            try await model.completeMove(from: docker, folders: docker.folders, allowTools: docker.allowTools,
                                         claude: claude, startAtLogin: false) { say("move: \($0)") }
            if removeAfter {
                try await model.removeDocker { say("remove: \($0)") }
            }
            say("set up")
        } catch {
            say("FAILED: \(error)")
        }
        model.stopNow()
        done.signal()
    }
    while done.wait(timeout: .now() + 0.1) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
}
