import CryptoKit
import Foundation

/// The embedding model, kept outside the app in Application Support so the
/// app stays small and updates don't carry 600 MB each time. On first run
/// it comes from Ollama's registry: the manifest must be the build
/// hippocampus pins, each file must match the manifest, and the relabeled
/// model must match the hash relabel.py produced. A matching blob from a
/// local Ollama, or a file the user points at, is used instead of a
/// download. The folder is left out of Time Machine; it can always be
/// fetched again.
struct ModelStore {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static let name = "embeddinggemma:300m"
    /// The sha256 of the registry manifest: the build hippocampus pins
    /// (lib/common.sh MODEL_BUILD) and reports at /api/tags.
    static let build = "85462619ee721b466c5927d109d4cb765861907d5417b9109caebc4e614679f1"
    /// The manifest's layers: Ollama's model file and the Gemma terms.
    /// Pinned too, so importing a file or reusing Ollama's copy works offline.
    static let modelDigest = "sha256:0800cbac9c2064dde519420e75e512a83cb360de3ad5df176185dc69652fc515"
    static let termsDigest = "sha256:1adbfec9dcf025cbf301c072f3847527468dcfa399da7491ee4a1c9e9f1b33e9"
    /// The model after relabeling for llama.cpp.
    static let relabeledSHA256 = "288d67d100dbe0b8f07cf1f863e8362e1030ca50b7b5d8fc131440fb2cba677e"
    static let registry = URL(string: "https://registry.ollama.ai/v2/library/embeddinggemma")!

    let dir: URL  // Application Support/<app>/models
    var model: URL { dir.appending(path: "embeddinggemma-300m.gguf") }
    var terms: URL { dir.appending(path: "GEMMA_TERMS.txt") }
    /// Size and modification time of the model when it was last verified,
    /// so a launch doesn't rehash 600 MB.
    private var stamp: URL { dir.appending(path: "embeddinggemma-300m.verified") }

    enum Stage {
        case checking(String)
        case downloading(done: Int64, total: Int64)
        case relabeling
    }

    /// True when the model is in place and was verified as it is now.
    var isReady: Bool {
        guard let want = try? String(contentsOf: stamp, encoding: .utf8) else { return false }
        return want == fingerprint(model)
    }

    /// Puts the model in place if it isn't already, and returns its path.
    /// `from` is a file the user chose: Ollama's blob or an already
    /// relabeled model.
    func ensure(from: URL? = nil, progress: @escaping (Stage) -> Void) async throws -> URL {
        if isReady { return model }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var d = dir
        try d.setResourceValues(values)

        // A model already here that only lost its stamp.
        if fm.fileExists(atPath: model.path(percentEncoded: false)) {
            progress(.checking("the model already here"))
            if try sha256(model) == Self.relabeledSHA256 { return try finish() }
            try fm.removeItem(at: model)
        }

        // The terms, whenever the registry is reachable; a later launch
        // tries again if it isn't.
        if !fm.fileExists(atPath: terms.path(percentEncoded: false)) {
            let tmp = dir.appending(path: "GEMMA_TERMS.txt.partial")
            try? fm.removeItem(at: tmp)
            if (try? await download(digest: Self.termsDigest, to: tmp) { _, _ in }) != nil {
                try? fm.moveItem(at: tmp, to: terms)
            }
        }

        // The raw blob: the user's file, a matching local Ollama blob, or a download.
        var raw: URL?
        var downloaded = false
        if let from {
            progress(.checking(from.lastPathComponent))
            let h = try sha256(from)
            if h == Self.relabeledSHA256 {
                try? fm.removeItem(at: model)
                try fm.copyItem(at: from, to: model)
                return try finish()
            }
            guard "sha256:" + h == Self.modelDigest else {
                throw Failure(description: "\(from.lastPathComponent) isn't \(Self.name) build \(Self.build.prefix(12))")
            }
            raw = from
        } else if let local = ollamaBlob(Self.modelDigest) {
            progress(.checking("Ollama's copy"))
            if "sha256:" + (try sha256(local)) == Self.modelDigest { raw = local }
        }
        if raw == nil {
            // Downloading: the registry's manifest must still be the pinned
            // build and list the pinned files.
            progress(.checking("the registry manifest"))
            let manifest = try await fetchManifest()
            guard try manifest.layer("model") == Self.modelDigest, try manifest.layer("license") == Self.termsDigest else {
                throw Failure(description: "the registry's manifest lists different files than the pinned build")
            }
            let partial = dir.appending(path: "ollama-blob.partial")
            try await download(digest: Self.modelDigest, to: partial) { done, total in
                progress(.downloading(done: done, total: total))
            }
            raw = partial
            downloaded = true
        }

        progress(.relabeling)
        let tmp = dir.appending(path: "embeddinggemma-300m.gguf.partial")
        try? fm.removeItem(at: tmp)
        try GGUF.relabel(from: raw!, to: tmp)
        if downloaded { try? fm.removeItem(at: raw!) }  // never a file that isn't ours
        let got = try sha256(tmp)
        guard got == Self.relabeledSHA256 else {
            try? fm.removeItem(at: tmp)
            throw Failure(description: "the relabeled model is \(got.prefix(12)), expected \(Self.relabeledSHA256.prefix(12))")
        }
        try fm.moveItem(at: tmp, to: model)
        return try finish()
    }

    private func finish() throws -> URL {
        try fingerprint(model).write(to: stamp, atomically: true, encoding: .utf8)
        return model
    }

    private func fingerprint(_ url: URL) -> String {
        let a = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        let size = (a?[.size] as? NSNumber)?.int64Value ?? -1
        let time = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        return "\(Self.relabeledSHA256) \(size) \(time)"
    }

    /// Ollama keeps blobs as models/blobs/sha256-<hex>, under OLLAMA_MODELS
    /// if that's set.
    private func ollamaBlob(_ digest: String) -> URL? {
        let env = ProcessInfo.processInfo.environment["OLLAMA_MODELS"]
        let root = env.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ollama/models")
        let blob = root.appending(path: "blobs/" + digest.replacingOccurrences(of: ":", with: "-"))
        return FileManager.default.fileExists(atPath: blob.path(percentEncoded: false)) ? blob : nil
    }

    private struct Manifest {
        let layers: [[String: Any]]

        func layer(_ kind: String) throws -> String {
            let type = "application/vnd.ollama.image." + kind
            guard let d = layers.first(where: { $0["mediaType"] as? String == type })?["digest"] as? String else {
                throw Failure(description: "the manifest has no \(kind) layer")
            }
            return d
        }
    }

    private func fetchManifest() async throws -> Manifest {
        var req = URLRequest(url: Self.registry.appending(path: "manifests/300m"))
        req.setValue("application/vnd.docker.distribution.manifest.v2+json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure(description: "the registry answered \((resp as? HTTPURLResponse)?.statusCode ?? 0) for the manifest")
        }
        let h = SHA256.hash(data: data).hex
        guard h == Self.build else {
            throw Failure(description: "the registry's \(Self.name) is build \(h.prefix(12)), not the pinned \(Self.build.prefix(12))")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return Manifest(layers: json?["layers"] as? [[String: Any]] ?? [])
    }

    /// Downloads a blob, resuming a partial file if there is one, and
    /// checks it against its digest.
    private func download(digest: String, to dst: URL, progress: @escaping (Int64, Int64) -> Void) async throws {
        try await BlobDownload(url: Self.registry.appending(path: "blobs/\(digest)"), file: dst,
                               progress: progress).run()
        guard "sha256:" + (try sha256(dst)) == digest else {
            try? FileManager.default.removeItem(at: dst)
            throw Failure(description: "the download didn't match \(digest.prefix(19)); try again")
        }
    }
}

func sha256(_ url: URL) throws -> String {
    let h = try FileHandle(forReadingFrom: url)
    defer { try? h.close() }
    var hasher = SHA256()
    while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().hex
}

extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// One file download that streams to disk, resumes from what's already on
/// disk (an HTTP Range request), and reports progress.
private final class BlobDownload: NSObject, URLSessionDataDelegate {
    let url: URL
    let file: URL
    let progress: (Int64, Int64) -> Void
    private var handle: FileHandle?
    private var done: Int64 = 0
    private var total: Int64 = 0
    private var continuation: CheckedContinuation<Void, Error>?

    init(url: URL, file: URL, progress: @escaping (Int64, Int64) -> Void) {
        self.url = url
        self.file = file
        self.progress = progress
    }

    func run() async throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: file.path(percentEncoded: false)) {
            fm.createFile(atPath: file.path(percentEncoded: false), contents: nil)
        }
        let h = try FileHandle(forWritingTo: file)
        done = Int64(try h.seekToEnd())
        handle = h
        var req = URLRequest(url: url)
        if done > 0 { req.setValue("bytes=\(done)-", forHTTPHeaderField: "Range") }
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate(); try? h.close() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            continuation = c
            session.dataTask(with: req).resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 206:
            total = done + response.expectedContentLength
        case 200:  // the server ignored the range: start over
            try? handle?.truncate(atOffset: 0)
            done = 0
            total = response.expectedContentLength
        case 416 where done > 0:  // nothing left to fetch; the hash check decides
            completionHandler(.cancel)
            continuation?.resume()
            continuation = nil
            return
        default:
            completionHandler(.cancel)
            continuation?.resume(throwing: ModelStore.Failure(description: "download answered \(status)"))
            continuation = nil
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
        } catch {
            dataTask.cancel()
            continuation?.resume(throwing: error)
            continuation = nil
            return
        }
        done += Int64(data.count)
        progress(done, total)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
        continuation = nil
    }
}
