import AppKit
import ServiceManagement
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
            MenuContent(model: AppDelegate.model, updates: AppDelegate.updates)
        } label: {
            Image(nsImage: Self.menuIcon)
        }
        .menuBarExtraStyle(.menu)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static let model = AppModel()
    @MainActor static let updates = Updates()

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            if Self.model.needsSetup { FirstRunWindow.show() } else { Self.model.start() }
            Self.updates.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Self.model.stopNow() }
    }

    /// Opening the app again (from Finder or Spotlight) while it runs shows
    /// a status window: a full menu bar can hide the icon, and this is the
    /// way back to it.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated {
            if Self.model.needsSetup { FirstRunWindow.show() } else { StatusWindow.show() }
        }
        return false
    }
}

/// Brings one of the app's windows to the front. Menu actions run while
/// the menu is still closing, and a menu-bar app (no Dock icon) asking to
/// become active then is ignored, so the window opened behind everything
/// and the first click seemed to do nothing. This waits for the menu to
/// finish, then insists.
@MainActor
func present(_ window: NSWindow) {
    DispatchQueue.main.async {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}

/// The menu's contents in a small window.
@MainActor
enum StatusWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let view = VStack(alignment: .leading, spacing: 8) {
                MenuContent(model: AppDelegate.model, updates: AppDelegate.updates)
            }
            .padding(20)
            .frame(minWidth: 340, alignment: .leading)
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = "hippocampus"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            window = w
        }
        window?.center()
        if let window { present(window) }
    }
}

/// Start at Login, through macOS's own login items (System Settings >
/// General > Login Items lists it), so the user can see and change it.
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var enabled = SMAppService.mainApp.status == .enabled
    @Published private(set) var problem: String?

    var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            problem = nil
        } catch {
            problem = "\(error.localizedDescription)"
        }
        enabled = SMAppService.mainApp.status == .enabled
        if needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}

struct MenuContent: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updates: Updates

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
        if let u = updates.available {
            Divider()
            Button("Update Available: \(u.version)…") { updates.download() }
        }
        Divider()
        if model.needsSetup {
            Button("Set Up hippocampus…") { FirstRunWindow.show() }
        } else if model.isRunning {
            Button("Collect Now") { model.collectNow() }
            Button("Stop hippocampus") { model.stop() }
        } else {
            Button("Start hippocampus") { model.start() }
                .disabled(model.isBusy)
        }
        Button("Open Logs") { model.openLogs() }
        if !model.needsSetup {
            Button("Settings…") { SettingsWindow.show() }
                .keyboardShortcut(",")
        }
        Divider()
        Button("Quit hippocampus") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private var headline: String {
        switch model.phase {
        case .idle: return model.needsSetup ? "hippocampus isn't set up yet" : "hippocampus"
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
