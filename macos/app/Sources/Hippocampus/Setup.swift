import Foundation

/// First-run setup, shared by the window (FirstRun.swift) and the `setup`
/// command: the checks, the repo folders, and Claude Code (setup.py).
/// What was chosen is kept in <root>/setup.json.
struct Setup {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    struct Choices: Codable {
        var folders: [String] = []
        var allowTools = true
        var done = false
        /// A Docker install moved into the app, kept until it's removed.
        var movedFrom: MovedFrom?
    }

    struct MovedFrom: Codable {
        var dir: String
        var project: String
        var conf: String
    }

    struct Checks {
        var claude: String?          // path to Claude Code's claude
        var claudeVersion: String?
        var commandLineTools = false // git for docs indexing needs them
        var dockerInstall: String?   // an existing Docker install's folder
    }

    let bundle: URL
    let root: URL

    var file: URL { root.appending(path: "setup.json") }
    var python: URL { bundle.appending(path: "Contents/Python/bin/python3") }
    var script: String { bundle.appending(path: "Contents/Resources/setup.py").path(percentEncoded: false) }

    func load() -> Choices {
        (try? JSONDecoder().decode(Choices.self, from: Data(contentsOf: file))) ?? Choices()
    }

    func save(_ c: Choices) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(c).write(to: file, options: .atomic)
    }

    /// Where a Docker install keeps its settings (what ./install writes).
    var dockerConf: URL {
        let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config")
        return xdg.appending(path: "hippocampus", directoryHint: .isDirectory)
    }

    /// The Docker install found by checks(), with its folders and choices.
    func dockerInstall(_ c: Checks) -> DockerInstall? {
        c.dockerInstall.flatMap { DockerInstall.find(conf: dockerConf, dir: $0) }
    }

    /// The Docker install that was moved into the app, while it's still there.
    func movedInstall() -> DockerInstall? {
        guard let m = load().movedFrom else { return nil }
        let d = DockerInstall(dir: m.dir, conf: URL(fileURLWithPath: m.conf), project: m.project, folders: [], allowTools: false)
        return ((try? d.containers()).map { !$0.isEmpty } ?? true) ? d : nil
    }

    func checks() -> Checks {
        var c = Checks()
        if let r = try? runSetup(["find-claude"]) {
            c.claude = r["claude"] as? String
            c.claudeVersion = r["version"] as? String
        }
        c.dockerInstall = (try? runSetup(["existing-install"]))?["dir"] as? String
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        c.commandLineTools = (try? p.run()) != nil && { p.waitUntilExit(); return p.terminationStatus == 0 }()
        return c
    }

    /// Asks macOS to install the Command Line Tools (its own dialog).
    func installCommandLineTools() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["--install"]
        try? p.run()
    }

    /// The folders repos can be indexed from: <root>/roots.json names each
    /// one, and <root>/repos/<name> links to it (what Docker mounts did).
    func applyFolders(_ folders: [String]) throws {
        let fm = FileManager.default
        let repos = root.appending(path: "repos", directoryHint: .isDirectory)
        try? fm.removeItem(at: repos)
        try fm.createDirectory(at: repos, withIntermediateDirectories: true)
        var names: [String: String] = [:]
        for f in folders {
            let base = URL(fileURLWithPath: f).lastPathComponent
            var name = base, n = 2
            while names[name] != nil { name = "\(base)-\(n)"; n += 1 }
            names[name] = f
            try fm.createSymbolicLink(atPath: repos.appending(path: name).path(percentEncoded: false),
                                      withDestinationPath: f)
        }
        let data = try JSONSerialization.data(withJSONObject: names, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: root.appending(path: "roots.json"), options: .atomic)
    }

    /// Installs and configures the Claude Code plugin for the running server.
    func installPlugin(claude: String, url: String, token: String, allowTools: Bool) throws -> [String] {
        let options: [String: Any] = [
            "claude": claude,
            "source": bundle.appending(path: "Contents/Resources/claude-plugin").path(percentEncoded: false),
            "market": root.appending(path: "claude-plugin").path(percentEncoded: false),
            "url": url, "token": token, "allow": allowTools,
        ]
        let r = try runSetup(["install"], stdin: try JSONSerialization.data(withJSONObject: options))
        let steps = r["steps"] as? [String] ?? []
        guard r["ok"] as? Bool == true else {
            throw Failure(description: (r["error"] as? String ?? "setup failed")
                + (steps.isEmpty ? "" : " (after: \(steps.joined(separator: "; ")))"))
        }
        return steps
    }

    /// Adds or removes the permission rules for the everyday tools.
    func setAllowTools(_ on: Bool) throws -> [String] {
        let r = try runSetup(["allow", on ? "on" : "off"])
        guard r["ok"] as? Bool == true else { throw Failure(description: r["error"] as? String ?? "failed") }
        return r["steps"] as? [String] ?? []
    }

    private func runSetup(_ args: [String], stdin: Data? = nil) throws -> [String: Any] {
        let p = Process()
        p.executableURL = python
        p.arguments = ["-I", "-B", script] + args
        let out = Pipe(), input = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = input
        try p.run()
        if let stdin { input.fileHandleForWriting.write(stdin) }
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(description: "setup.py: \(String(decoding: data, as: UTF8.self).prefix(400))")
        }
        return json
    }
}
