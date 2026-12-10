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

    let settings: Stack.Settings
    let root: URL
    private var stack: Stack?
    private var embeds: EmbedServer?
    private var poller: Timer?

    init() {
        var s = Stack.Settings()
        let env = ProcessInfo.processInfo.environment
        if let d = env["HIPPOCAMPUS_CLAUDE_DIR"] { s.claudeDir = URL(fileURLWithPath: d) }
        settings = s
        root = (try? supportRoot()) ?? FileManager.default.temporaryDirectory
    }

    var isRunning: Bool { phase == .running }
    var isBusy: Bool {
        switch phase {
        case .preparingModel, .starting, .stopping: return true
        default: return false
        }
    }

    func start() {
        guard !isBusy, !isRunning else { return }
        phase = .preparingModel("Checking the model")
        let settings = settings
        let root = root
        Task {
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
            } catch {
                phase = .failed("\(error)")
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        phase = .stopping
        poller?.invalidate()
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

    private func request(_ method: String, _ path: String) async throws -> Data {
        guard let stack else { throw Postgres.Failure(description: "not running") }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(settings.port)\(path)")!)
        req.httpMethod = method
        req.setValue("Bearer \(try stack.token())", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 10
        return try await URLSession.shared.data(for: req).0
    }
}
