import AppKit
import SwiftUI

/// Settings: what first run asked, changeable afterwards.
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    /// Brings the window forward if it's open; otherwise opens a fresh one,
    /// so it shows what's saved now and no message from last time.
    static func show() {
        if let w = window, w.isVisible {
            present(w)
            return
        }
        let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: AppDelegate.model)))
        w.title = "hippocampus Settings"
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        window = w
        w.center()
        present(w)
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @StateObject private var login = LoginItem()
    @ObservedObject private var updates = AppDelegate.updates
    @State private var folders: [String] = []
    @State private var allowTools = true
    @State private var loaded = false
    @State private var working = false
    @State private var message: String?
    @State private var failed = false
    @State private var hasDocker = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("Folders with repos") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Claude can index the docs of git repos in these folders. hippocampus only reads them; it never changes your files. Removing a folder here stops indexing there, and asks about repos already in the index.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    FolderList(folders: $folders)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            Toggle("Let Claude use the everyday hippocampus tools without asking", isOn: $allowTools)
                .accessibilityIdentifier("settings.allowTools")
            Toggle("Start hippocampus when you log in",
                   isOn: Binding(get: { login.enabled }, set: { login.set($0) }))
                .accessibilityIdentifier("settings.startAtLogin")
            if let p = login.problem { Text(p).foregroundStyle(.red) }
            Toggle("Check for updates once a day (asks GitHub for the latest hippocampus release)",
                   isOn: Binding(get: { updates.enabled }, set: { updates.enabled = $0 }))
                .accessibilityIdentifier("settings.checkUpdates")

            GroupBox("Claude Code") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("The hippocampus plugin talks to this app at \(model.serverURL). If Claude Code doesn't show hippocampus's tools, or after reinstalling Claude Code, set it up again.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Set Up Claude Code Again") { setUpAgain() }.disabled(working)
                        .accessibilityIdentifier("settings.setUpAgain")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            GroupBox("Conversations") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Take a conversation out of hippocampus for good. Claude can't do this; only you can.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Forget a Conversation…") { ForgetWindow.show() }
                        .accessibilityIdentifier("settings.forget")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            if hasDocker {
                GroupBox("Docker install") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("The Docker install this app was moved from is stopped and still on disk.")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("Remove the Docker Install…") { removeDocker() }
                            .accessibilityIdentifier("settings.removeDocker")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }
            }

            HStack {
                Text("Data: \(shortPath(model.root.path(percentEncoded: false)))")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Show in Finder") { NSWorkspace.shared.open(model.root) }
            }

            if working {
                ProgressView().controlSize(.small)
            } else if let message {
                Label(message, systemImage: failed ? "xmark.octagon.fill" : "checkmark.circle.fill")
                    .foregroundStyle(failed ? Color.red : Color.green)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.message")
            }
        }
        .padding(24)
        .frame(width: 540, alignment: .leading)
        .onAppear {
            let c = model.setup.load()
            folders = c.folders
            allowTools = c.allowTools
            loaded = true
            let setup = model.setup
            Task { hasDocker = await Task.detached { setup.movedInstall() != nil }.value }
        }
        // Loading the saved values in onAppear also fires these; only a
        // value that differs from what's saved is a change. (The one-value
        // onChange, for macOS 13; the saved list is the "before".)
        .onChange(of: folders) { new in
            let saved = model.setup.load().folders
            guard loaded, new != saved else { return }
            let removed = saved.filter { !new.contains($0) }
            Task { await save(new, removed: removed) }
        }
        .onChange(of: allowTools) { on in
            guard loaded, on != model.setup.load().allowTools else { return }
            working = true
            Task {
                do {
                    let steps = try await model.updateAllowTools(on)
                    say(nil, steps.first ?? (on ? "The everyday tools were already allowed." : "Nothing to remove."))
                } catch {
                    say(error, nil)
                }
            }
        }
    }

    /// Saves the folder list. For a removed folder with indexed repos in it,
    /// asks whether to remove them from the index or keep them searchable
    /// (they stop updating either way, since the folder isn't read any more).
    /// The repos' files are never touched.
    private func save(_ folders: [String], removed: [String]) async {
        var notes: [String] = []
        for folder in removed {
            guard let repos = await model.indexedRepos(in: folder) else {
                notes.append("hippocampus isn't running, so repos already indexed in \(shortPath(folder)) were kept.")
                continue
            }
            guard !repos.isEmpty else { continue }
            let alert = NSAlert()
            let name = URL(fileURLWithPath: folder).lastPathComponent
            alert.messageText = repos.count == 1 ? "\(name) has an indexed repo" : "\(name) has \(repos.count) indexed repos"
            alert.informativeText = repos.map { "• " + URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "\n")
                + "\n\nRemove them from hippocampus's index, or keep them searchable? Either way your repos and their files aren't touched; this only changes what Claude can search. Repos kept in the index stop updating; you can remove them later by asking Claude."
            alert.addButton(withTitle: "Remove from Index")
            alert.addButton(withTitle: "Keep in Index")
            guard alert.runModal() == .alertFirstButtonReturn else {
                notes.append("Kept \(repos.count == 1 ? "1 repo" : "\(repos.count) repos") from \(name) in the index, no longer updated.")
                continue
            }
            do {
                for r in repos { try await model.unindex(r) }
                notes.append("Removed \(repos.count == 1 ? "1 repo" : "\(repos.count) repos") in \(name) from the index; the files are untouched.")
            } catch {
                say(error, nil)
                return
            }
        }
        do {
            try model.updateFolders(folders)
            say(nil, (["Folders saved."] + notes).joined(separator: " "))
        } catch {
            say(error, nil)
        }
    }

    private func removeDocker() {
        guard confirmRemoveDocker() else { return }
        working = true
        Task {
            do {
                var lines: [String] = []
                try await model.removeDocker { lines.append($0) }
                hasDocker = false
                say(nil, lines.joined(separator: "\n"))
            } catch {
                say(error, nil)
            }
        }
    }

    private func setUpAgain() {
        working = true
        Task {
            do {
                let steps = try await model.setUpClaudeCodeAgain()
                say(nil, steps.joined(separator: "\n") + "\nStart a new Claude Code session to use it.")
            } catch {
                say(error, nil)
            }
        }
    }

    /// Shows a result under the settings. Success fades after 5 seconds;
    /// an error stays until the next change.
    private func say(_ error: Error?, _ text: String?) {
        working = false
        failed = error != nil
        let shown = error.map { "Couldn't do that: \($0)" } ?? text
        message = shown
        guard error == nil else { return }
        Task {
            try? await Task.sleep(for: .seconds(5))
            if message == shown { withAnimation { message = nil } }
        }
    }
}
