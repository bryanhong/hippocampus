import AppKit
import Foundation

/// The menu-bar app's state: gets the model, runs the Stack and the
/// embedding server, and polls the server's /status for the menu.
@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparingModel(String)
        case starting
        case running
        case stopping
        case stopped
        case failed(String)
    }

    struct Status {
        var conversations = 0
        var docs = 0
        var memories = 0
        var waiting = 0
        var minutesLeft = 0
        var problem: String?
        var lastCollected: Int?  // seconds ago
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var status: Status?
    /// First run hasn't finished: the app shows FirstRun instead of starting.
    @Published private(set) var needsSetup: Bool

    let settings: Stack.Settings
    let root: URL
    private var stack: Stack?
    private var embeds: EmbedServer?
    private var poller: Timer?
    /// Asks the collector to run when conversations or memory change.
    private var watcher: Watcher?

    init() {
        var s = Stack.Settings()
        let env = ProcessInfo.processInfo.environment
        if let d = env["HIPPOCAMPUS_CLAUDE_DIR"] { s.claudeDir = URL(fileURLWithPath: d) }
        settings = s
        root = (try? supportRoot()) ?? FileManager.default.temporaryDirectory
        setup = Setup(bundle: Bundle.main.bundleURL, root: root)
        needsSetup = !setup.load().done
    }

    let setup: Setup
    var serverURL: String { "http://127.0.0.1:\(settings.port)" }

    var isRunning: Bool { phase == .running }
    var isBusy: Bool {
        switch phase {
        case .preparingModel, .starting, .stopping: return true
        default: return false
        }
    }

    func start() {
        guard !isBusy, !isRunning, !needsSetup else { return }
        Task { try? await run() }
    }

    /// Gets the model if needed and starts everything; phase says how far
    /// it got, and .failed why it stopped.
    func run() async throws {
        guard !isBusy, !isRunning else { return }
        phase = .preparingModel("Checking the model")
        let settings = settings
        let root = root
        do {
            let store = try modelStore()
            var last = -1
            let model = try await store.ensure { stage in
                let text: String?
                switch stage {
                case .checking: text = "Checking the model"
                case .relabeling: text = "Preparing the model"
                case .downloading(let done, let total):
                    let pct = total > 0 ? Int(done * 100 / total) : 0
                    guard pct != last else { return }
                    last = pct
                    text = "Downloading the model: \(pct)% of \(total >> 20) MB"
                }
                if let text { Task { @MainActor in self.phase = .preparingModel(text) } }
            }
            phase = .starting
            let bundle = Bundle.main.bundleURL
            let (embeds, stack) = try await Task.detached {
                let embeds = try EmbedServer(embedder: try Embedder(modelPath: model.path(percentEncoded: false)),
                                             port: settings.embedPort)
                try embeds.startAndWait()
                let stack = Stack(bundle: bundle, root: root, settings: settings)
                do {
                    try stack.start()
                } catch {
                    stack.stop()
                    embeds.shutdown()
                    throw error
                }
                return (embeds, stack)
            }.value
            self.embeds = embeds
            self.stack = stack
            phase = .running
            startPolling()
            let claude = settings.claudeDir
            watcher = Watcher(paths: [claude.appending(path: "projects"), claude.appending(path: "memory")]) {
                Task { @MainActor in self.collectNow() }
            }
        } catch {
            phase = .failed("\(error)")
            throw error
        }
    }

    /// First run: keep the choices, link the folders, start everything,
    /// then set up Claude Code against the running server. `log` hears
    /// each step.
    func completeSetup(folders: [String], allowTools: Bool, claude: String, startAtLogin: Bool,
                       log: @escaping (String) -> Void) async throws {
        var choices = setup.load()
        choices.folders = folders
        choices.allowTools = allowTools
        try setup.save(choices)
        try setup.applyFolders(folders)
        log("Saved \(folders.count == 1 ? "1 folder" : "\(folders.count) folders")")
        try await run()
        log("hippocampus is running")
        guard let stack else { throw Setup.Failure(description: "the server isn't running") }
        let token = try stack.token()
        let setup = setup, url = serverURL
        let steps = try await Task.detached {
            try setup.installPlugin(claude: claude, url: url, token: token, allowTools: allowTools)
        }.value
        steps.forEach(log)
        if startAtLogin {
            let login = LoginItem()
            login.set(true)
            log(login.enabled ? "Turned on Start at Login" : "Start at Login: \(login.problem ?? "needs approval in System Settings")")
        }
        choices.done = true
        try setup.save(choices)
        needsSetup = false
    }

    /// First run on a Mac with the Docker install: copy it into the app,
    /// then set up as usual with its folders and choices. If anything
    /// fails, the app's copy is cleared and Docker's server and collector
    /// are started again, so nothing has moved.
    func completeMove(from docker: DockerInstall, folders: [String], allowTools: Bool, claude: String,
                      startAtLogin: Bool, log: @escaping (String) -> Void) async throws {
        let pg = Postgres(home: Bundle.main.bundleURL.appending(path: "Contents/Postgres", directoryHint: .isDirectory),
                          root: root)
        let root = root
        let fm = FileManager.default
        // Only into an empty app: clearing a failed move must never touch
        // data the app already had.
        guard !fm.fileExists(atPath: root.appending(path: "postgres/PG_VERSION").path(percentEncoded: false)) else {
            throw Setup.Failure(description: "the app already has a database, so the Docker install wasn't moved into it")
        }
        do {
            _ = try await Task.detached { try docker.copy(into: root, pg: pg, log: log) }.value
            if ProcessInfo.processInfo.environment["HIPPOCAMPUS_TEST_FAIL_MOVE"] == "after-copy" {
                throw Setup.Failure(description: "failing on purpose for a test")
            }
            var c = setup.load()
            c.movedFrom = Setup.MovedFrom(dir: docker.dir, project: docker.project, conf: docker.conf.path(percentEncoded: false))
            try setup.save(c)
            try await completeSetup(folders: folders, allowTools: allowTools, claude: claude,
                                    startAtLogin: startAtLogin, log: log)
            await refresh()
            if let s = status {
                log("Search works here now: \(s.conversations) conversations, \(s.docs) docs, \(s.memories) memories"
                    + (s.waiting > 0 ? ", \(s.waiting) passages still to embed" : ""))
            }
        } catch {
            stopNow()
            phase = .failed("\(error)")
            // All of these were made by this move (the app was empty).
            for name in ["postgres", "archive", "collector.json", "setup.json", "move", "postgres.log"] {
                try? fm.removeItem(at: root.appending(path: name))
            }
            docker.restartDocker()
            throw Setup.Failure(description: "\(error). Nothing was moved; the Docker install is running again.")
        }
    }

    /// Removes the Docker install that was moved in, then forgets it, along
    /// with the database dump kept until now.
    func removeDocker(log: @escaping (String) -> Void) async throws {
        guard let d = setup.movedInstall() else { return }
        try await Task.detached { try d.remove(log: log) }.value
        var c = setup.load()
        c.movedFrom = nil
        try setup.save(c)
        try? FileManager.default.removeItem(at: root.appending(path: "move"))
        log("Removed the database copy kept for the move")
    }

    // MARK: settings

    /// Takes effect right away: the server and collector read the folder
    /// list on every pass.
    func updateFolders(_ folders: [String]) throws {
        var c = setup.load()
        c.folders = folders
        try setup.save(c)
        try setup.applyFolders(folders)
    }

    /// Indexed repos inside a folder, or nil when the server isn't running
    /// to say.
    func indexedRepos(in folder: String) async -> [String]? {
        guard isRunning, let data = try? await request("GET", "/repos"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let indexed = json["indexed"] as? [[String: Any]] else { return nil }
        return indexed.compactMap { $0["path"] as? String }.filter { $0 == folder || $0.hasPrefix(folder + "/") }
    }

    /// Forgets a conversation (POST /forget); returns how many exchanges
    /// were deleted.
    func forget(_ sessionID: String) async throws -> Int {
        let data = try await request("POST", "/forget", json: ["session_id": sessionID])
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let n = json?["exchanges_deleted"] as? Int else {
            throw Setup.Failure(description: json?["error"] as? String ?? "the server didn't say")
        }
        return n
    }

    /// Session IDs already forgotten, or none when the server isn't running.
    func forgottenIDs() async -> Set<String> {
        guard isRunning, let data = try? await request("GET", "/forgotten"),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return Set(list.compactMap { $0["session_id"] as? String })
    }

    /// Removes a repo from the index: it leaves the list and its stored
    /// sections go. The repo's own files aren't touched.
    func unindex(_ path: String) async throws {
        let data = try await request("POST", "/repos/remove", json: ["path": path])
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard json?["ok"] as? Bool == true else {
            throw Setup.Failure(description: json?["error"] as? String ?? "couldn't unindex \(path)")
        }
    }

    func updateAllowTools(_ on: Bool) async throws -> [String] {
        var c = setup.load()
        c.allowTools = on
        try setup.save(c)
        let setup = setup
        return try await Task.detached { try setup.setAllowTools(on) }.value
    }

    /// Claude Code again: the plugin, its address and token, and the rules.
    func setUpClaudeCodeAgain() async throws -> [String] {
        let setup = setup, url = serverURL, allow = setup.load().allowTools
        let token = try Stack(bundle: Bundle.main.bundleURL, root: root, settings: settings).token()
        return try await Task.detached {
            guard let claude = setup.checks().claude else {
                throw Setup.Failure(description: "Claude Code isn't installed")
            }
            return try setup.installPlugin(claude: claude, url: url, token: token, allowTools: allow)
        }.value
    }

    func stop() {
        guard isRunning else { return }
        phase = .stopping
        poller?.invalidate()
        watcher = nil
        let stack = stack, embeds = embeds
        self.stack = nil
        self.embeds = nil
        Task {
            await Task.detached {
                stack?.stop()
                embeds?.shutdown()
            }.value
            status = nil
            phase = .stopped
        }
    }

    /// For quitting: stops everything before returning.
    func stopNow() {
        poller?.invalidate()
        watcher = nil
        stack?.stop()
        embeds?.shutdown()
        stack = nil
        embeds = nil
    }

    func collectNow() {
        Task { _ = try? await request("POST", "/sync") }
    }

    func openLogs() {
        NSWorkspace.shared.open(root.appending(path: "logs", directoryHint: .isDirectory))
    }

    // MARK: status

    private func startPolling() {
        poller?.invalidate()
        poller = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            Task { @MainActor in await self.refresh() }
        }
        Task { await refresh() }
    }

    func refresh() async {
        guard isRunning, let data = try? await request("GET", "/status"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        var s = Status()
        let stored = json["stored"] as? [String: [String: Any]] ?? [:]
        func items(_ source: String) -> Int { stored[source]?["items"] as? Int ?? 0 }
        s.conversations = items("conversation")
        s.docs = items("doc")
        s.memories = items("memory")
        let e = json["embeddings"] as? [String: Any] ?? [:]
        s.waiting = e["waiting"] as? Int ?? 0
        s.minutesLeft = e["minutes_left"] as? Int ?? 0
        s.problem = e["problem"] as? String
        let runs = json["collector"] as? [String: [String: Any]] ?? [:]
        s.lastCollected = runs.values.compactMap { $0["age_seconds"] as? Int }.min()
        status = s
    }

    private func request(_ method: String, _ path: String, json: [String: Any]? = nil) async throws -> Data {
        guard let stack else { throw Postgres.Failure(description: "not running") }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(settings.port)\(path)")!)
        req.httpMethod = method
        if let json {
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        req.setValue("Bearer \(try stack.token())", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 10
        return try await URLSession.shared.data(for: req).0
    }
}
