import AppKit
import Foundation

/// Once at launch and then once a day, asks GitHub for hippocampus's latest
/// release. If it's newer than this app, the menu offers this Mac's zip
/// (apple-silicon or intel); installing is replacing the app by hand, and
/// the data and settings in Application Support stay. Settings can turn
/// the check off. It's the only request the app makes besides fetching the
/// model. HIPPOCAMPUS_UPDATE_URL points it elsewhere, for tests.
@MainActor
final class Updates: ObservableObject {
    struct Available: Equatable {
        let version: String
        let url: URL   // this Mac's zip, or the release page if it has none
    }

    static let releases = URL(string: ProcessInfo.processInfo.environment["HIPPOCAMPUS_UPDATE_URL"]
                              ?? "https://api.github.com/repos/bryanhong/hippocampus/releases/latest")!
    static let defaultsKey = "checkForUpdates"

    @Published private(set) var available: Available?
    private var timer: Timer?

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.defaultsKey)
            objectWillChange.send()
            if newValue { start() } else { stop(); available = nil }
        }
    }

    var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    func start() {
        guard enabled, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { _ in
            Task { @MainActor in await self.check() }
        }
        Task { await check() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func check() async {
        guard enabled else { return }
        var req = URLRequest(url: Self.releases)
        req.setValue("hippocampus-mac-app", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { return }
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard Self.newer(latest, than: current) else {
            available = nil
            return
        }
        #if arch(arm64)
        let kind = "apple-silicon"
        #else
        let kind = "intel"
        #endif
        let assets = json["assets"] as? [[String: Any]] ?? []
        let zip = assets.first { ($0["name"] as? String)?.contains(kind) == true }?["browser_download_url"] as? String
        let page = json["html_url"] as? String
        guard let link = (zip ?? page).flatMap(URL.init(string:)) else { return }
        available = Available(version: latest, url: link)
    }

    /// Dotted version numbers, compared part by part (0.10.0 > 0.9.1).
    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    func download() {
        if let url = available?.url { NSWorkspace.shared.open(url) }
    }
}
