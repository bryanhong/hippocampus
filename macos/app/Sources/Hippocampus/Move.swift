import Foundation

/// Moving a Docker install of hippocampus into the app. Docker's copy is
/// only stopped and read from: its server and collector are stopped so
/// nothing changes mid-copy, its database is dumped from its postgres
/// container and restored into the app's, and its archived transcripts and
/// collector state are copied out. Its folders and choices carry over. It
/// stays on disk, startable again, until the person removes it (remove()).
struct DockerInstall {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    let dir: String          // the repo checkout it runs from
    let conf: URL            // ~/.config/hippocampus
    let project: String      // the compose project name
    let folders: [String]
    let allowTools: Bool

    /// The Docker install whose settings are in `conf`, if that's what's there.
    static func find(conf: URL, dir: String) -> DockerInstall? {
        let env = readEnv(conf.appending(path: "env"))
        guard !env.isEmpty || FileManager.default.fileExists(atPath: conf.appending(path: "roots.json").path) else { return nil }
        var folders: [String] = []
        if let data = try? Data(contentsOf: conf.appending(path: "roots.json")),
           let roots = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            folders = roots.values.sorted()
        }
        var d = DockerInstall(dir: dir, conf: conf, project: env["COMPOSE_PROJECT_NAME"] ?? "hippocampus",
                              folders: folders, allowTools: env["ALLOW_TOOLS"] == "y")
        // ./install doesn't always write the project name down; compose
        // labels each container with the folder it was started from.
        if let found = try? d.docker(["ps", "-a", "--filter", "label=com.docker.compose.project.working_dir=\(dir)",
                                      "--format", "{{.Label \"com.docker.compose.project\"}}"])
            .split(separator: "\n").first {
            d = DockerInstall(dir: dir, conf: conf, project: String(found), folders: folders, allowTools: d.allowTools)
        }
        return d
    }

    static func readEnv(_ url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for line in text.split(separator: "\n") where line.contains("=") && !line.hasPrefix("#") {
            let parts = line.split(separator: "=", maxSplits: 1)
            out[String(parts[0])] = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) : ""
        }
        return out
    }

    // MARK: docker

    static var dockerPath: String? {
        ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    @discardableResult
    func docker(_ args: [String], to file: URL? = nil) throws -> String {
        guard let path = Self.dockerPath else { throw Failure(description: "the docker command isn't installed") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = URL(fileURLWithPath: path).deletingLastPathComponent().path + ":/usr/bin:/bin"
        p.environment = env
        let err = Pipe()
        p.standardError = err
        let out = Pipe()
        var handle: FileHandle?
        if let file {
            FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil)
            handle = try FileHandle(forWritingTo: file)
            p.standardOutput = handle
        } else {
            p.standardOutput = out
        }
        try p.run()
        let text = file == nil ? String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) : ""
        let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        try? handle?.close()
        guard p.terminationStatus == 0 else {
            throw Failure(description: "docker \(args.prefix(2).joined(separator: " ")): \(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return text
    }

    /// Is Docker running? (The move needs it; Docker Desktop may be closed.)
    func dockerRunning() -> Bool { (try? docker(["info", "--format", "{{.ServerVersion}}"])) != nil }

    /// service -> (container ID, running)
    func containers() throws -> [String: (id: String, running: Bool)] {
        let out = try docker(["ps", "-a", "--filter", "label=com.docker.compose.project=\(project)",
                              "--format", "{{.Label \"com.docker.compose.service\"}} {{.ID}} {{.State}}"])
        var c: [String: (String, Bool)] = [:]
        for line in out.split(separator: "\n") {
            let f = line.split(separator: " ")
            if f.count >= 3 { c[String(f[0])] = (String(f[1]), f[2] == "running") }
        }
        return c
    }

    func volumes() throws -> [String] {
        try docker(["volume", "ls", "-q", "--filter", "label=com.docker.compose.project=\(project)"])
            .split(separator: "\n").map(String.init)
    }

    // MARK: moving

    struct Counts: Equatable, CustomStringConvertible {
        var rows: [String: [Int]] = [:]   // source -> [passages, embedded]
        var plans = 0
        var repos = 0
        var description: String {
            rows.keys.sorted().map { "\($0) \(rows[$0]![0]) (\(rows[$0]![1]) embedded)" }.joined(separator: ", ")
                + ", \(plans) plans, \(repos) repos"
        }
    }

    static let countsSQL = """
        select 'r', source, count(*), count(embedding) from chunks group by source
        union all select 'p', 'plans', count(*), 0 from plans
        union all select 'x', 'repos', count(*), 0 from repos
        """

    static func parseCounts(_ text: String) -> Counts {
        var c = Counts()
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "|").map(String.init)
            guard f.count == 4, let a = Int(f[2]), let b = Int(f[3]) else { continue }
            switch f[0] {
            case "r": c.rows[f[1]] = [a, b]
            case "p": c.plans = a
            default: c.repos = a
            }
        }
        return c
    }

    /// Copies Docker's data into the app's data folder (`root`), with the
    /// app's Postgres (`pg`) restoring it. Returns the counts, which match
    /// on both sides or this throws. Docker's server and collector stay
    /// stopped afterwards; restartDocker() undoes that if the move goes no
    /// further.
    func copy(into root: URL, pg: Postgres, log: (String) -> Void) throws -> Counts {
        guard dockerRunning() else {
            throw Failure(description: "Docker isn't running. Open Docker Desktop, then try again.")
        }
        var c = try containers()
        guard let postgres = c["postgres"] else {
            throw Failure(description: "the Docker install's database container (\(project)) isn't there")
        }
        if !postgres.running {
            try docker(["start", postgres.id])
            log("Started the Docker install's database")
        }
        for _ in 0..<60 {
            if (try? docker(["exec", postgres.id, "pg_isready", "-U", "hippocampus", "-d", "hippocampus"])) != nil { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        for s in ["collector", "server"] where c[s]?.running == true {
            try docker(["stop", c[s]!.id])
        }
        log("Stopped the Docker install's server and collector, so nothing changes while copying")
        c = try containers()

        let before = Self.parseCounts(try docker(["exec", postgres.id, "psql", "-U", "hippocampus", "-d", "hippocampus",
                                                  "-X", "-At", "-c", Self.countsSQL]))
        let work = root.appending(path: "move", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let dump = work.appending(path: "hippocampus.dump")
        try docker(["exec", postgres.id, "pg_dump", "-U", "hippocampus", "-d", "hippocampus", "-Fc"], to: dump)
        log("Copied the database: \(before)")

        let archive = root.appending(path: "archive", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        if let server = c["server"] {
            try docker(["cp", "\(server.id):/archive/.", archive.path(percentEncoded: false)])
            let n = (try? FileManager.default.contentsOfDirectory(atPath: archive.path(percentEncoded: false)).count) ?? 0
            log("Copied the archived transcripts (\(n) files)")
        }
        if let collector = c["collector"] {
            // What the collector already sent, so nothing is sent twice.
            if (try? docker(["cp", "\(collector.id):/state/state.json", root.appending(path: "collector.json").path(percentEncoded: false)])) != nil {
                log("Copied what the collector had already sent")
            }
        }

        _ = try pg.initIfNeeded()
        pg.stopLeftover()
        let server = try pg.start()
        defer { pg.stop(server) }
        try pg.ensureDatabase("hippocampus")
        let tables = try pg.sql("select count(*) from information_schema.tables where table_name = 'chunks'", database: "hippocampus")
        guard tables.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
            throw Failure(description: "the app already has data, so the Docker install wasn't copied over it")
        }
        try pg.run("pg_restore", ["-h", pg.socketDir.path(percentEncoded: false), "-U", pg.user, "-d", "hippocampus",
                                  "--no-owner", "--exit-on-error", dump.path(percentEncoded: false)])
        let after = Self.parseCounts(try pg.sql(Self.countsSQL, database: "hippocampus"))
        guard after == before else {
            throw Failure(description: "the copy doesn't match: Docker has \(before), the app has \(after)")
        }
        log("Restored it into the app; the counts match")
        return after
    }

    /// Starts Docker's server and collector again (a move that didn't finish).
    func restartDocker() {
        guard let c = try? containers() else { return }
        for s in ["server", "collector"] { if let id = c[s]?.id { _ = try? docker(["start", id]) } }
    }

    /// Removes the Docker install: its containers, volumes (its copy of the
    /// data) and image, and its settings files. The repo checkout it ran
    /// from stays, and so does the app's copy.
    func remove(log: (String) -> Void) throws {
        let c = try containers()
        if !c.isEmpty {
            try docker(["rm", "-f"] + c.values.map(\.id))
            log("Removed its \(c.count) containers")
        }
        let v = try volumes()
        if !v.isEmpty {
            try docker(["volume", "rm"] + v)
            log("Removed its \(v.count) volumes")
        }
        if (try? docker(["image", "rm", "hippocampus:local"])) != nil { log("Removed its image") }
        let fm = FileManager.default
        for name in ["env", "compose.override.yaml", "roots.json", "repos", "memory", "last-up.log", "last-pull.log"] {
            try? fm.removeItem(at: conf.appending(path: name))
        }
        // The links ./install made in the repo folder to those files.
        for name in [".env", "compose.override.yaml", ".roots.json", ".repos", ".memory"] {
            let p = URL(fileURLWithPath: dir).appending(path: name).path(percentEncoded: false)
            if (try? fm.destinationOfSymbolicLink(atPath: p)) != nil { try? fm.removeItem(atPath: p) }
        }
        log("Removed its settings files; \(shortPath(dir)) itself is still there")
    }
}
