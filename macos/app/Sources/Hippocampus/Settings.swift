import AppKit
import SwiftUI

/// Settings: what first run asked, changeable afterwards.
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: AppDelegate.model)))
            w.title = "hippocampus Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            window = w
        }
        window?.center()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @StateObject private var login = LoginItem()
    @State private var folders: [String] = []
    @State private var allowTools = true
    @State private var loaded = false
    @State private var working = false
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("Folders with repos") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Claude can index the docs of git repos in these folders. Removing a folder stops new indexing there; repos already indexed stay searchable until you unindex them.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    FolderList(folders: $folders)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            Toggle("Let Claude use the everyday hippocampus tools without asking", isOn: $allowTools)
            Toggle("Start hippocampus when you log in",
                   isOn: Binding(get: { login.enabled }, set: { login.set($0) }))
            if let p = login.problem { Text(p).foregroundStyle(.red) }

            GroupBox("Claude Code") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("The hippocampus plugin talks to this app at \(model.serverURL). If Claude Code doesn't show hippocampus's tools, or after reinstalling Claude Code, set it up again.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Set Up Claude Code Again") { setUpAgain() }.disabled(working)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            HStack {
                Text("Data: \(shortPath(model.root.path(percentEncoded: false)))")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Show in Finder") { NSWorkspace.shared.open(model.root) }
            }

            if working {
                ProgressView().controlSize(.small)
            } else if let message {
                Text(message).foregroundStyle(failed ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .frame(width: 540, alignment: .leading)
        .onAppear {
            let c = model.setup.load()
            folders = c.folders
            allowTools = c.allowTools
            loaded = true
        }
        .onChange(of: folders) { _, new in
            guard loaded else { return }
            do {
                try model.updateFolders(new)
                say(nil, "Folders saved.")
            } catch {
                say(error, nil)
            }
        }
        .onChange(of: allowTools) { _, on in
            guard loaded else { return }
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

    private func say(_ error: Error?, _ text: String?) {
        working = false
        failed = error != nil
        message = error.map { "Couldn't do that: \($0)" } ?? text
    }
}
