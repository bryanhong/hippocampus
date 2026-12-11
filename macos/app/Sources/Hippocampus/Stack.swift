import Foundation

/// Everything hippocampus runs, started in order and kept running:
/// Postgres, the embedding server (in this process), then the Python
/// server and collector from the bundled Python, configured the way
/// compose.yaml configures the containers but with real paths:
///
///   <root>/postgres          the database cluster; its socket is in <root>
///   <root>/archive           compressed transcripts (the archive volume)
///   <root>/collector.json    the collector's state (the state volume)
///   <root>/repos/<name>      links to the folders repos are read from
///   <root>/roots.json        {"<name>": "<that folder's path>"}
///   <root>/memory            links to memory folders outside ~/.claude
///   <root>/logs/*.log        server and collector output
final class Stack {
    struct Settings {
        var port: UInt16 = 18765        // the MCP server; 127.0.0.1 only
        var embedPort: UInt16 = 11435   // the embedding server; 127.0.0.1 only
        var claudeDir: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude")
        var interval = 300              // collector seconds between passes
    }

    let bundle: URL
    let root: URL
    let settings: Settings
    let pg: Postgres
    private var postgres: Process?
    private var children: [String: Process] = [:]
    private var stopping = false
    private let lock = NSLock()   // guards children and stopping
    private let queue = DispatchQueue(label: "hippocampus.stack")

    init(bundle: URL, root: URL, settings: Settings) {
        self.bundle = bundle
        self.root = root
        self.settings = settings
        pg = Postgres(home: bundle.appending(path: "Contents/Postgres", directoryHint: .isDirectory), root: root)
    }

    var python: URL { bundle.appending(path: "Contents/Python/bin/python3") }
    var launcher: String { bundle.appending(path: "Contents/Resources/launch.py").path(percentEncoded: false) }
    var logs: URL { root.appending(path: "logs", directoryHint: .isDirectory) }

    /// The server's token (Token.swift: the login keychain).
    func token() throws -> String { try Token.get(root: root) }

    /// Starts Postgres and the Python processes. The embedding server is
    /// started by the caller, before this.
    func start() throws {
        let fm = FileManager.default
        for d in ["archive", "repos", "memory", "logs"] {
            try fm.createDirectory(at: root.appending(path: d), withIntermediateDirectories: true)
        }
        try linkOutsideMemory()
        let roots = root.appending(path: "roots.json")
        if !fm.fileExists(atPath: roots.path(percentEncoded: false)) {
            try Data("{}".utf8).write(to: roots)
        }
        _ = try pg.initIfNeeded()
        pg.stopLeftover()
        postgres = try pg.start()
        try pg.ensureDatabase("hippocampus")
        let token = try token()
        let home = fm.homeDirectoryForCurrentUser.path(percentEncoded: false)
        let shared: [String: String] = [
            "TOKEN": token,
            "HOST_HOME": home.hasSuffix("/") ? String(home.dropLast()) : home,
            "TZ": TimeZone.current.identifier,
            "REPOS_DIR": root.appending(path: "repos").path(percentEncoded: false),
            "ROOTS_FILE": roots.path(percentEncoded: false),
            // git is the system's (/usr/bin); zstd is next to python.
            "PATH": python.deletingLastPathComponent().path(percentEncoded: false) + ":/usr/bin:/bin",
            "HOME": home,
            "LANG": "en_US.UTF-8",
            "HIPPOCAMPUS_APP_PID": String(getpid()),  // launch.py exits when this app does
        ]
        let server = shared.merging([
            "HOST": "127.0.0.1",
            "PORT": String(settings.port),
            "PGHOST": pg.socketDir.path(percentEncoded: false),
            "PGPORT": "5432",
            "PGDATABASE": "hippocampus",
            "PGUSER": pg.user,
            "PGPASSWORD": "",
            "OLLAMA_URL": "http://127.0.0.1:\(settings.embedPort)",
            "EMBED_MODEL": EmbedServer.modelName,
            "EMBED_MODEL_BUILD": EmbedServer.modelDigest,
            "ARCHIVE_DIR": root.appending(path: "archive").path(percentEncoded: false),
        ]) { $1 }
        let collector = shared.merging([
            "SERVER_URL": "http://127.0.0.1:\(settings.port)",
            "CLAUDE_DIR": settings.claudeDir.path(percentEncoded: false),
            "MEMORY_DIR": root.appending(path: "memory").path(percentEncoded: false),
            "STATE_FILE": root.appending(path: "collector.json").path(percentEncoded: false),
            "INTERVAL": String(settings.interval),
        ]) { $1 }
        // launch.py exits each one if this app goes away.
        try launch("server", ["-I", "-B", launcher, "hippocampus"], server)
        try launch("collector", ["-I", "-B", launcher, "hippocampus.collector"], collector)
    }

    /// Claude's memory in a folder outside ~/.claude (autoMemoryDirectory)
    /// is linked as <root>/memory/<name>, where the collector reads extra
    /// memory folders. Named as ./install names it (lib/common.sh
    /// outside_memory), so a moved Docker install keeps the same names.
    /// ~/.claude/memory itself, even as a link, the collector already reads.
    func linkOutsideMemory() throws {
        let fm = FileManager.default
        let dir = root.appending(path: "memory", directoryHint: .isDirectory)
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let claude = settings.claudeDir
        func real(_ u: URL) -> String { u.resolvingSymlinksInPath().path(percentEncoded: false).trimmingSuffix("/") }
        var covered = Set<String>()
        covered.insert(real(claude.appending(path: "memory")))
        for p in (try? fm.contentsOfDirectory(at: claude.appending(path: "projects"), includingPropertiesForKeys: nil)) ?? [] {
            covered.insert(real(p.appending(path: "memory")))
        }
        guard let data = try? Data(contentsOf: claude.appending(path: "settings.json")),
              let s = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var v = s["autoMemoryDirectory"] as? String, !v.isEmpty else { return }
        if v.hasPrefix("~/") { v = fm.homeDirectoryForCurrentUser.path(percentEncoded: false).trimmingSuffix("/") + v.dropFirst(1) }
        let target = URL(fileURLWithPath: (v as NSString).expandingTildeInPath)
        var isDir: ObjCBool = false
        let path = real(target)
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue, !covered.contains(path) else { return }
        let base = target.lastPathComponent.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "-", options: .regularExpression)
        try fm.createSymbolicLink(atPath: dir.appending(path: base.isEmpty ? "memory" : base).path(percentEncoded: false),
                                  withDestinationPath: path)
    }

    /// Runs a Python module, logs to <root>/logs/<name>.log, and starts it
    /// again (after 5 seconds) if it exits while the stack is running.
    private func launch(_ name: String, _ args: [String], _ env: [String: String]) throws {
        let log = logs.appending(path: "\(name).log")
        if !FileManager.default.fileExists(atPath: log.path(percentEncoded: false)) {
            FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil)
        }
        let handle = try FileHandle(forWritingTo: log)
        handle.seekToEndOfFile()
        let p = Process()
        p.executableURL = python
        p.arguments = args
        p.environment = env
        p.currentDirectoryURL = root
        p.standardOutput = handle
        p.standardError = handle
        p.terminationHandler = { [weak self] proc in
            try? handle.close()
            guard let self, !self.lock.withLock({ self.stopping }) else { return }
            say("\(name) exited (\(proc.terminationStatus)); restarting in 5 s; see \(log.path(percentEncoded: false))")
            self.queue.asyncAfter(deadline: .now() + 5) {
                guard !self.lock.withLock({ self.stopping }) else { return }
                do { try self.launch(name, args, env) } catch { say("\(name): couldn't restart: \(error)") }
            }
        }
        try p.run()
        lock.withLock { children[name] = p }
        say("\(name): started (pid \(p.processIdentifier)), log \(log.path(percentEncoded: false))")
    }

    /// Stops the collector, then the server, then Postgres.
    func stop() {
        let procs: [Process] = lock.withLock {
            stopping = true
            return ["collector", "server"].compactMap { children[$0] }
        }
        for p in procs where p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        if let postgres { pg.stop(postgres) }
    }
}

extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        count > suffix.count && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
