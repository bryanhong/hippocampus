import AppKit
import SwiftUI

/// The first-run window: checks, folders, options, then Set Up.
@MainActor
enum FirstRunWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: FirstRunView(model: AppDelegate.model)))
            w.title = "Set Up hippocampus"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            window = w
        }
        window?.center()
        if let window { present(window) }
    }

    static func close() { window?.close() }
}

struct FirstRunView: View {
    @ObservedObject var model: AppModel
    @State private var checks: Setup.Checks?
    @State private var folders: [String] = []
    @State private var allowTools = true
    @State private var startAtLogin = true
    @State private var working = false
    @State private var log: [String] = []
    @State private var error: String?
    @State private var finished = false
    /// The Docker install this Mac already has, to move in; and whether
    /// Docker is running so it can be read.
    @State private var docker: DockerInstall?
    @State private var dockerRunning = false
    @State private var moved = false
    @State private var removed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Set Up hippocampus").font(.title2).bold()
            Text("hippocampus keeps a searchable memory of your Claude Code conversations, Claude's memory files, and the docs in repos you choose, so Claude can look up past work. Everything stays on this Mac.")
                .fixedSize(horizontal: false, vertical: true)

            if finished {
                done
            } else if working {
                progress
            } else {
                form
            }
        }
        .padding(24)
        .frame(width: 560, alignment: .leading)
        .task { if checks == nil { refreshChecks() } }
    }

    // MARK: before setting up

    @ViewBuilder private var form: some View {
        GroupBox("Before starting") {
            VStack(alignment: .leading, spacing: 8) {
                if let c = checks {
                    check(c.claude != nil, c.claude.map { "Claude Code \(versionNumber(c.claudeVersion)) (\(shortPath($0)))" }
                          ?? "Claude Code isn't installed. Install it, then Check Again.")
                    check(c.commandLineTools, c.commandLineTools
                          ? "Apple's Command Line Tools (git, for repo docs)"
                          : "Apple's Command Line Tools aren't installed; indexing repo docs needs their git.")
                    if !c.commandLineTools {
                        Button("Install Command Line Tools…") { model.setup.installCommandLineTools() }
                    }
                    if docker != nil {
                        check(dockerRunning, dockerRunning
                              ? "Docker is running, so your Docker install can be moved in"
                              : "Your Docker install can't be read while Docker is closed. Open Docker Desktop, then Check Again.")
                            .accessibilityIdentifier("firstrun.dockerCheck")
                    }
                    Button("Check Again") { refreshChecks() }.accessibilityIdentifier("firstrun.checkAgain")
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }

        if let d = docker {
            GroupBox("Your Docker install") {
                Text("hippocampus is already set up here with Docker (\(shortPath(d.dir))). Set Up moves it into the app: its database, archived transcripts, folders and choices are copied over, so nothing is collected or embedded again. Docker's copy is stopped and kept until you remove it.")
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                    .accessibilityIdentifier("firstrun.dockerInfo")
            }
        }

        GroupBox("Folders with repos") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Claude can index the docs of git repos in these folders, when you ask it to. macOS will ask once to let hippocampus read a folder like Documents; that's what it's for. Conversations and memory are read from ~/.claude either way.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                FolderList(folders: $folders)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }

        Toggle("Let Claude use the everyday hippocampus tools without asking (searching, reading past conversations, listing and indexing repos, reading and updating plans). Removing a repo and closing or deleting a plan still ask.", isOn: $allowTools)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("firstrun.allowTools")
        Toggle("Start hippocampus when you log in", isOn: $startAtLogin)
            .accessibilityIdentifier("firstrun.startAtLogin")

        Text("The first start fetches the 600 MB search model, or uses Ollama's copy if this Mac has one. It's Google's EmbeddingGemma, provided under and subject to the Gemma Terms of Use (ai.google.dev/gemma/terms); a copy is kept with it.")
            .font(.callout).foregroundStyle(.secondary)

        HStack {
            Spacer()
            Button(docker == nil ? "Set Up" : "Move and Set Up") { setUp() }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("firstrun.setUp")
                .disabled(!ready)
        }
    }

    private var ready: Bool {
        guard let c = checks else { return false }
        return c.claude != nil && (docker == nil || dockerRunning)
    }

    // MARK: setting up

    @ViewBuilder private var progress: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(log, id: \.self) { line in
                Label(line, systemImage: "checkmark").foregroundStyle(.secondary)
            }
            if let error {
                Label(error, systemImage: "xmark.octagon").foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("firstrun.error")
                HStack {
                    Button("Open Logs") { model.openLogs() }
                    Button("Back") { working = false; self.error = nil; log = [] }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(phaseText)
                }
            }
        }
    }

    private var phaseText: String {
        switch model.phase {
        case .preparingModel(let what): return what
        case .starting: return "Starting hippocampus"
        case .running: return "Setting up Claude Code"
        default: return "Working"
        }
    }

    @ViewBuilder private var done: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(log, id: \.self) { line in
                Label(line, systemImage: "checkmark").foregroundStyle(.secondary)
            }
        }
        Text("All set. Start a new Claude Code session (or run /reload-plugins in one that's open) and Claude can search your past work. New conversations are collected as they're written; hippocampus is in the menu bar.")
            .fixedSize(horizontal: false, vertical: true)
        if moved && !removed {
            Text("Your Docker install is stopped and still on disk. Once you're happy with the app, remove it to free the space (Settings can do it later too).")
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            if moved && !removed {
                Button("Remove the Docker Install…") { removeDocker() }
                    .accessibilityIdentifier("firstrun.removeDocker")
            }
            Spacer()
            Button("Done") { FirstRunWindow.close() }.keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("firstrun.done")
        }
    }

    // MARK: actions

    private func refreshChecks() {
        checks = nil
        let setup = model.setup
        Task {
            let c = await Task.detached { setup.checks() }.value
            let d = setup.dockerInstall(c)
            dockerRunning = await Task.detached { d?.dockerRunning() ?? false }.value
            if let d, docker == nil {
                // Its folders and choices, to start from.
                folders = d.folders
                allowTools = d.allowTools
            }
            docker = d
            checks = c
        }
    }

    private func setUp() {
        guard let claude = checks?.claude else { return }
        working = true
        log = []
        error = nil
        Task {
            do {
                let note: (String) -> Void = { line in Task { @MainActor in log.append(line) } }
                if let docker {
                    try await model.completeMove(from: docker, folders: folders, allowTools: allowTools, claude: claude,
                                                 startAtLogin: startAtLogin, log: note)
                    moved = true
                } else {
                    try await model.completeSetup(folders: folders, allowTools: allowTools, claude: claude,
                                                  startAtLogin: startAtLogin, log: note)
                }
                finished = true
            } catch {
                self.error = "\(error)"
            }
        }
    }

    private func removeDocker() {
        guard confirmRemoveDocker() else { return }
        Task {
            do {
                try await model.removeDocker { line in Task { @MainActor in log.append(line) } }
                removed = true
            } catch {
                log.append("Couldn't remove it: \(error)")
            }
        }
    }

    // MARK: helpers

    private func check(_ ok: Bool, _ text: String) -> some View {
        Label(text, systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(ok ? Color.green : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func versionNumber(_ v: String?) -> String {
        v?.split(separator: " ").first.map(String.init) ?? ""
    }
}

func shortPath(_ p: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
    let h = home.hasSuffix("/") ? String(home.dropLast()) : home
    return p.hasPrefix(h + "/") ? "~" + p.dropFirst(h.count) : p
}

/// The folders repos can be indexed from, with Add and Remove; first run
/// and Settings both use it.
struct FolderList: View {
    @Binding var folders: [String]

    var body: some View {
        ForEach(folders, id: \.self) { f in
            HStack {
                Image(systemName: "folder")
                Text(shortPath(f))
                Spacer()
                Button("Remove") { folders.removeAll { $0 == f } }
                    .accessibilityIdentifier("folder.remove." + URL(fileURLWithPath: f).lastPathComponent)
            }
        }
        if folders.isEmpty {
            Text("No folders yet.").foregroundStyle(.secondary)
        }
        Button("Add Folder…") { add() }.accessibilityIdentifier("folder.add")
    }

    private func add() {
        // For macos/test-ui: the folders to "pick", one per line, instead of
        // the open panel (a system dialog a test can't drive reliably).
        if let picks = ProcessInfo.processInfo.environment["HIPPOCAMPUS_UITEST_PICK"] {
            for p in picks.split(separator: "\n").map(String.init) where !folders.contains(p) { folders.append(p) }
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose folders that hold git repos"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let path = "/" + url.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !folders.contains(path) { folders.append(path) }
        }
    }
}

/// Asks before removing a moved Docker install; says exactly what goes.
@MainActor
func confirmRemoveDocker() -> Bool {
    let alert = NSAlert()
    alert.messageText = "Remove the Docker install?"
    alert.informativeText = "This removes its Docker containers, its data volumes (its own copy of your hippocampus data; the app has its copy) and its image, and its settings in ~/.config/hippocampus. The folder it ran from stays, and so does everything in the app."
    alert.addButton(withTitle: "Remove")
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
}
