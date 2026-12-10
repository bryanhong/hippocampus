import AppKit
import SwiftUI

/// Forgetting conversations, as ./forget does: the server deletes a
/// conversation's exchanges and archived transcript and won't store it
/// again. Claude has no tool for this, on purpose; only the person can.
struct Conversation: Identifiable, Hashable {
    let id: String        // the session ID: the transcript's file name
    let file: URL
    let first: String     // the first thing typed
    let folder: String    // where it started
    let when: Date
}

enum Conversations {
    /// Every top-level transcript in <claude>/projects/<folder>/, newest
    /// first, described from its start (only the first part of each file is
    /// read; some are hundreds of MB).
    static func scan(_ claudeDir: URL) -> [Conversation] {
        let fm = FileManager.default
        let projects = claudeDir.appending(path: "projects", directoryHint: .isDirectory)
        var out: [Conversation] = []
        for dir in (try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where f.pathExtension == "jsonl" {
                let when = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let (first, cwd) = describe(f)
                out.append(Conversation(id: f.deletingPathExtension().lastPathComponent, file: f,
                                        first: first ?? "(nothing typed yet)", folder: cwd ?? dir.lastPathComponent,
                                        when: when))
            }
        }
        return out.sorted { $0.when > $1.when }
    }

    /// The first message typed and the folder it was typed in, the way
    /// ./forget describes a transcript.
    static func describe(_ f: URL) -> (String?, String?) {
        guard let h = try? FileHandle(forReadingFrom: f) else { return (nil, nil) }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: 512 << 10)) ?? Data()
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let e = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  e["type"] as? String == "user", e["isMeta"] as? Bool != true, e["isSidechain"] as? Bool != true
            else { continue }
            let content = (e["message"] as? [String: Any])?["content"]
            var text = content as? String ?? ""
            if let blocks = content as? [[String: Any]] {
                text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: " ")
            }
            text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !text.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("Caveat:") {
                return (text, e["cwd"] as? String)
            }
        }
        return (nil, nil)
    }

    /// The transcript and its folder (subagent transcripts, saved tool
    /// output) to the Trash, where they can still be put back.
    static func trash(_ c: Conversation) throws {
        try FileManager.default.trashItem(at: c.file, resultingItemURL: nil)
        let folder = c.file.deletingPathExtension()
        if FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) {
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        }
    }
}

@MainActor
enum ForgetWindow {
    private static var window: NSWindow?

    static func show() {
        if let w = window, w.isVisible { present(w); return }
        let w = NSWindow(contentViewController: NSHostingController(rootView: ForgetView(model: AppDelegate.model)))
        w.title = "Forget a Conversation"
        w.styleMask = [.titled, .closable, .resizable]
        w.isReleasedWhenClosed = false
        window = w
        w.center()
        present(w)
    }
}

struct ForgetView: View {
    @ObservedObject var model: AppModel
    @State private var all: [Conversation] = []
    @State private var forgotten: Set<String> = []
    @State private var query = ""
    @State private var loading = true
    @State private var message: String?
    @State private var failed = false

    private var shown: [Conversation] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter { $0.first.lowercased().contains(q) || $0.folder.lowercased().contains(q) || $0.id.hasPrefix(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Forgetting a conversation deletes what hippocampus stored from it, and it won't be collected again. Claude can't do this; only you can, here.")
                .fixedSize(horizontal: false, vertical: true)
            if !model.isRunning {
                Label("Start hippocampus to forget conversations.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            TextField("Search by what you typed, the folder, or a session ID", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("forget.search")
            if loading {
                ProgressView().controlSize(.small)
            } else if shown.isEmpty {
                Text(all.isEmpty ? "No conversations found." : "Nothing matches.").foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(shown) { c in row(c) }
                }
            }
            .frame(minHeight: 240)
            if let message {
                Label(message, systemImage: failed ? "xmark.octagon.fill" : "checkmark.circle.fill")
                    .foregroundStyle(failed ? Color.red : Color.green)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("forget.message")
            }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 420)
        .task { await reload() }
    }

    private func row(_ c: Conversation) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(c.first).lineLimit(2)
                Text("\(c.when.formatted(date: .abbreviated, time: .shortened)) · \(shortPath(c.folder))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if forgotten.contains(c.id) {
                Text("Forgotten").foregroundStyle(.secondary)
                    .accessibilityIdentifier("forget.done." + c.id)
            } else {
                Button("Forget…") { forget(c) }
                    .disabled(!model.isRunning)
                    .accessibilityIdentifier("forget.button." + c.id)
            }
        }
    }

    private func reload() async {
        let dir = model.settings.claudeDir
        all = await Task.detached { Conversations.scan(dir) }.value
        forgotten = await model.forgottenIDs()
        loading = false
    }

    private func forget(_ c: Conversation) {
        let alert = NSAlert()
        alert.messageText = "Forget this conversation?"
        alert.informativeText = "“\(c.first.prefix(160))”\n\nWhat hippocampus stored from it is deleted for good, and it won't be collected again."
        alert.addButton(withTitle: "Forget")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Also move its transcript to the Trash (Claude Code can't resume it after that)"
        alert.suppressionButton?.state = .off
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let trash = alert.suppressionButton?.state == .on
        Task {
            do {
                let n = try await model.forget(c.id)
                var text = "Forgot it: \(n == 1 ? "1 exchange" : "\(n) exchanges") deleted from hippocampus."
                if trash {
                    try Conversations.trash(c)
                    text += " The transcript is in the Trash."
                }
                failed = false
                message = text
                await reload()
            } catch {
                failed = true
                message = "Couldn't forget it: \(error)"
            }
        }
    }
}
