import CoreServices
import Foundation

/// Watches folders with FSEvents and calls `changed` when something in them
/// changes, at most once every `every` seconds, but always once after the
/// last change, so new conversations and memory reach hippocampus within
/// about half a minute instead of waiting for the collector's 5-minute
/// pass. A running Claude Code session writes to its transcript constantly;
/// the spacing keeps that from asking for a run every few seconds.
final class Watcher {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "hippocampus.watcher")
    private let every: TimeInterval
    private let changed: () -> Void
    private var lastFired = Date.distantPast
    private var pending = false

    init(paths: [URL], every: TimeInterval = 30, changed: @escaping () -> Void) {
        self.every = every
        self.changed = changed
        let existing = paths.map { $0.path(percentEncoded: false) }.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<Watcher>.fromOpaque(info).takeUnretainedValue().noticed()
        }
        stream = FSEventStreamCreate(nil, callback, &context, existing as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2.0,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
    }

    deinit { stop() }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    /// On the watcher's queue.
    private func noticed() {
        let wait = lastFired.addingTimeInterval(every).timeIntervalSinceNow
        if wait <= 0 {
            fire()
        } else if !pending {
            pending = true
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.pending = false
                self?.fire()
            }
        }
    }

    private func fire() {
        lastFired = Date()
        changed()
    }
}
