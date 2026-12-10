import Foundation

/// The Postgres that ships inside the app: its binaries live in the bundle,
/// its data in Application Support. It listens only on a Unix socket next
/// to the data, never on a network port.
struct Postgres {
    let home: URL      // Contents/Postgres in the bundle: bin, lib, share
    let root: URL      // ~/Library/Application Support/<name>
    var data: URL { root.appending(path: "postgres", directoryHint: .isDirectory) }
    var socketDir: URL { root }
    var log: URL { root.appending(path: "postgres.log") }
    let user = "hippocampus"

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Unix socket paths are limited to 103 bytes on macOS.
    var socketPath: String { socketDir.appending(path: ".s.PGSQL.5432").path(percentEncoded: false) }

    func tool(_ name: String) -> URL { home.appending(path: "bin/\(name)") }

    /// Runs one of the bundled tools and returns its output, or throws with it.
    @discardableResult
    func run(_ name: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = tool(name)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw Failure(description: "\(name) exited \(p.terminationStatus): \(text)")
        }
        return text
    }

    /// Creates the database cluster the first time. Local connections are
    /// trusted: only this user can reach the socket, inside their own
    /// Library folder.
    func initIfNeeded() throws -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: data.appending(path: "PG_VERSION").path(percentEncoded: false)) {
            return false
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try run("initdb", ["-D", data.path(percentEncoded: false), "-U", user, "--auth=trust",
                           "-E", "UTF8", "--locale=C"])
        return true
    }

    /// Starts the server as a child process and waits until it accepts
    /// connections.
    func start() throws -> Process {
        guard socketPath.utf8.count <= 103 else {
            throw Failure(description: "socket path too long (\(socketPath.utf8.count) bytes): \(socketPath)")
        }
        FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil)
        let logHandle = try FileHandle(forWritingTo: log)
        logHandle.seekToEndOfFile()
        let p = Process()
        p.executableURL = tool("postgres")
        p.arguments = ["-D", data.path(percentEncoded: false),
                       "-c", "listen_addresses=",
                       "-c", "unix_socket_directories=\(socketDir.path(percentEncoded: false))"]
        p.standardOutput = logHandle
        p.standardError = logHandle
        try p.run()
        for _ in 0..<100 {
            if (try? run("pg_isready", ["-h", socketDir.path(percentEncoded: false), "-U", user, "-q"])) != nil {
                return p
            }
            guard p.isRunning else {
                throw Failure(description: "postgres exited \(p.terminationStatus); see \(log.path(percentEncoded: false))")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        p.terminate()
        throw Failure(description: "postgres didn't start within 10 seconds; see \(log.path(percentEncoded: false))")
    }

    /// Fast shutdown (SIGINT): rolls back open transactions and stops cleanly.
    func stop(_ p: Process) {
        guard p.isRunning else { return }
        kill(p.processIdentifier, SIGINT)
        p.waitUntilExit()
    }

    func sql(_ query: String, database: String = "postgres") throws -> String {
        try run("psql", ["-h", socketDir.path(percentEncoded: false), "-U", user, "-d", database,
                         "-X", "-At", "-v", "ON_ERROR_STOP=1", "-c", query])
    }
}
