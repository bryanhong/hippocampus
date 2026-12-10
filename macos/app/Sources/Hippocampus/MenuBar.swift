import AppKit
import SwiftUI

/// The app as people see it: an item in the menu bar, no Dock icon
/// (LSUIElement). It starts hippocampus at launch and stops it on quit.
struct HippocampusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    /// The pixel hippo head (macos/icons/make-icons.swift), as a template
    /// image so macOS tints it for light and dark menu bars.
    static let menuIcon: NSImage = {
        let image = Bundle.main.image(forResource: "MenuIcon") ?? NSImage(systemSymbolName: "brain.head.profile",
                                                                          accessibilityDescription: nil)!
        image.isTemplate = true
        image.accessibilityDescription = "hippocampus"
        return image
    }()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: AppDelegate.model)
        } label: {
            Image(nsImage: Self.menuIcon)
        }
        .menuBarExtraStyle(.menu)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { Self.model.start() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Self.model.stopNow() }
    }
}

struct MenuContent: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Text(headline)
        if model.isRunning, let s = model.status {
            Text([Self.count(s.conversations, "conversation"), Self.count(s.docs, "doc"),
                  Self.count(s.memories, "memory", "memories")].joined(separator: ", "))
            if let problem = s.problem {
                Text("Embeddings paused: \(problem)")
            } else if s.waiting > 0 {
                Text("Embedding \(Self.count(s.waiting, "passage")), about \(max(s.minutesLeft, 1)) min left")
            } else {
                Text("Search is up to date")
            }
            if let ago = s.lastCollected {
                Text("Last collected \(Self.ago(ago))")
            }
        }
        Divider()
        if model.isRunning {
            Button("Collect Now") { model.collectNow() }
            Button("Stop hippocampus") { model.stop() }
        } else {
            Button("Start hippocampus") { model.start() }
                .disabled(model.isBusy)
        }
        Button("Open Logs") { model.openLogs() }
        Divider()
        Button("Quit hippocampus") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private var headline: String {
        switch model.phase {
        case .idle: return "hippocampus"
        case .preparingModel(let what): return what
        case .starting: return "Starting"
        case .running: return "hippocampus is running"
        case .stopping: return "Stopping"
        case .stopped: return "hippocampus is stopped"
        case .failed(let why): return "Couldn't start: \(why)"
        }
    }

    static func count(_ n: Int, _ one: String, _ many: String? = nil) -> String {
        "\(n) \(n == 1 ? one : many ?? one + "s")"
    }

    static func ago(_ seconds: Int) -> String {
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86400: return "\(seconds / 3600) h ago"
        default: return "\(seconds / 86400) days ago"
        }
    }
}
