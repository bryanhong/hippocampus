// Drives the built Mac app through its windows and checks what it shows
// and what it saves. Run after macos/bundle:
//
//   swift macos/test-ui.swift [--keep]
//
// It quits a running hippocampus app first (they'd share ports), then runs
// one against throwaway everything: data in Application Support's
// hippocampus-uitest, and Claude Code's config, ~/.config and the folders
// it reads all under /tmp/hippocampus-uitest. The real Claude Code
// setup, Login Items and data aren't touched (Start at Login is switched
// off before Set Up). The model is linked from an existing install
// (HIPPOCAMPUS_TEST_MODELS, default hippocampus-test's) so it isn't
// downloaded again. --keep leaves the test data for a look afterwards.
//
// It uses the accessibility API (the Terminal running it needs
// Accessibility permission) and the controls' accessibility identifiers.
// It never takes screenshots.
import AppKit
import ApplicationServices

// MARK: setup

// Unbuffered, so a run that stops early still shows how far it got.
setvbuf(stdout, nil, _IONBF, 0)
let fm = FileManager.default
let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
// ARCH picks the build to test (macos/build/<arch>/): this Mac's kind by
// default; x86_64 on Apple silicon runs the Intel build under Rosetta.
let arch = ProcessInfo.processInfo.environment["ARCH"] ?? {
    #if arch(arm64)
    return "arm64"
    #else
    return "x86_64"
    #endif
}()
let app = repo.appending(path: "macos/build/\(arch)/Hippocampus.app")
let bundleID = "io.github.bryanhong.hippocampus"
let tmp = URL(fileURLWithPath: "/tmp/hippocampus-uitest")
let support = fm.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
let keep = CommandLine.arguments.contains("--keep")
/// --move and --remove-docker: macos/test-move uses these to drive moving
/// a Docker install through the windows, against its throwaway install
/// (HIPPOCAMPUS_MOVETEST_HOME, the fake home), instead of the main test.
let moveMode: String? = CommandLine.arguments.contains("--move") ? "move"
    : CommandLine.arguments.contains("--remove-docker") ? "remove-docker" : nil
let moveHome = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HIPPOCAMPUS_MOVETEST_HOME"] ?? "/tmp/hippo-movetest/home")
let root = support.appending(path: moveMode == nil ? "hippocampus-uitest" : "hippocampus-movetest")

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok    \(what)" : "  FAIL  \(what)")
    if !ok { failures += 1 }
}
func step(_ s: String) { print("\n\(s)") }
func sleep(_ s: Double) { Thread.sleep(forTimeInterval: s) }
func wait(_ timeout: Double, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        sleep(0.25)
    }
    return cond()
}

@discardableResult
func sh(_ args: [String], env: [String: String] = [:], input: String? = nil) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    let inp = Pipe()
    p.standardInput = inp
    try! p.run()
    if let input { inp.fileHandleForWriting.write(Data(input.utf8)) }
    try? inp.fileHandleForWriting.close()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

// A locked screen shows no app windows, so every check would fail for a
// reason that has nothing to do with the app.
if (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true {
    print("The screen is locked; the windows can't be tested. Unlock it and run again (and leave the Mac alone while it runs).")
    exit(2)
}
guard AXIsProcessTrusted() else {
    print("This needs Accessibility permission for the app running it (System Settings > Privacy & Security > Accessibility).")
    exit(2)
}
guard fm.fileExists(atPath: app.path) else {
    print("Build the app first: ARCH=\(arch) macos/bundle")
    exit(2)
}

func running() -> [NSRunningApplication] { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) }
/// Processes whose executable is inside the app (the app, Postgres,
/// Python): by executable path, not command line, so a shell that merely
/// mentions the app doesn't count.
func leftovers() -> Int {
    let (_, out) = sh(["ps", "-axo", "pid=,comm="])
    let mine = out.split(separator: "\n").filter { $0.contains("Hippocampus.app/Contents/") }
    lastLeftovers = mine.joined(separator: "\n")
    return mine.count
}
var lastLeftovers = ""

if !running().isEmpty {
    print("Quitting the running hippocampus app (it would share ports with the test).")
    running().forEach { $0.terminate() }
    _ = wait(20) { running().isEmpty }
}
// Anything an earlier run left (a test that stopped part way): its
// Postgres for a test data folder, and Python children.
if leftovers() > 0 {
    print("Stopping what an earlier run left running:\n" + lastLeftovers)
    sh(["pkill", "-f", "Hippocampus.app/Contents/Python/bin/python3"])
    for line in sh(["ps", "-axo", "command="]).1.split(separator: "\n")
    where line.contains("Hippocampus.app/Contents/Postgres/bin/postgres") && line.contains("-D ") {
        let exe = String(line.split(separator: " ")[0])
        if let r = line.range(of: " -D "), let end = line.range(of: "/ -c ", range: r.upperBound..<line.endIndex),
           line[r.upperBound..<end.lowerBound].contains("hippocampus-") && (line.contains("uitest") || line.contains("movetest")) {
            sh([exe.replacingOccurrences(of: "bin/postgres", with: "bin/pg_ctl"), "-D",
                String(line[r.upperBound..<end.lowerBound]), "-m", "fast", "-w", "stop"])
        }
    }
    _ = wait(10) { leftovers() == 0 }
}

let claudeDir = tmp.appending(path: "claude"), claudeConfig = tmp.appending(path: "claude-config")
let xdg = tmp.appending(path: "xdg"), repos = tmp.appending(path: "repos")
let alpha = repos.appending(path: "alpha-repo")
// A conversation for the collector to pick up, and for Forget to forget.
let sid = "0badc0de-1111-4222-8333-444455556666"
let convo = claudeDir.appending(path: "projects/-tmp-hippocampus-uitest")
let lines: [[String: Any]] = [
    ["type": "user", "uuid": "u-1", "sessionId": sid, "timestamp": "2026-12-10T10:00:00Z", "cwd": repos.path,
     "message": ["role": "user", "content": "How do I tune the harpsichord before the recital?"]],
    ["type": "assistant", "uuid": "a-1", "message": ["role": "assistant", "content": [["type": "text", "text": "Start from A and tune by fifths."]]]],
    ["type": "user", "uuid": "u-2", "sessionId": sid, "timestamp": "2026-12-10T10:01:00Z", "cwd": repos.path,
     "message": ["role": "user", "content": "And the bass strings?"]],
    ["type": "assistant", "uuid": "a-2", "message": ["role": "assistant", "content": [["type": "text", "text": "Octaves down from the tuned middle."]]]],
]
let transcript = convo.appending(path: "\(sid).jsonl")
// Claude's memory kept outside ~/.claude (autoMemoryDirectory).
let outsideMemory = tmp.appending(path: "notes memory")

if moveMode == nil {
    try? fm.removeItem(at: tmp)
    try? fm.removeItem(at: root)
    for d in [claudeDir.appending(path: "projects"), claudeConfig, xdg, alpha, root, convo, outsideMemory] {
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    try "# Alpha\n\nThe alpha repo describes how the night ferry loads bicycles.\n".write(
        to: alpha.appending(path: "README.md"), atomically: true, encoding: .utf8)
    sh(["git", "-C", alpha.path, "init", "-q"])
    sh(["git", "-C", alpha.path, "add", "README.md"])
    sh(["git", "-C", alpha.path, "-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-qm", "Add README"])
    try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        .joined(separator: "\n").appending("\n").write(to: transcript, atomically: true, encoding: .utf8)
    try "---\nname: lantern\ndescription: test\n---\n\nThe lighthouse lantern is cleaned on Sundays.\n".write(
        to: outsideMemory.appending(path: "lantern.md"), atomically: true, encoding: .utf8)
    try JSONSerialization.data(withJSONObject: ["autoMemoryDirectory": outsideMemory.path])
        .write(to: claudeDir.appending(path: "settings.json"))
    // A newer "release", in place of GitHub's, for the update check.
    try JSONSerialization.data(withJSONObject: [
        "tag_name": "v99.0.0", "html_url": "https://example.invalid/release",
        "assets": [["name": "hippocampus-99.0.0-apple-silicon.zip", "browser_download_url": "https://example.invalid/as.zip"],
                   ["name": "hippocampus-99.0.0-intel.zip", "browser_download_url": "https://example.invalid/intel.zip"]],
    ]).write(to: tmp.appending(path: "latest.json"))
    // A model already on this Mac: the installed app's, or a test install's.
    let models = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HIPPOCAMPUS_TEST_MODELS"]
                     ?? ["hippocampus", "hippocampus-test"].map { support.appending(path: "\($0)/models").path }
                        .first { fm.fileExists(atPath: $0 + "/embeddinggemma-300m.verified") }
                     ?? support.appending(path: "hippocampus/models").path)
    if fm.fileExists(atPath: models.path) {
        try fm.createSymbolicLink(at: root.appending(path: "models"), withDestinationURL: models)
    } else {
        print("No model to link (\(models.path)); first run will download it.")
    }
}

let env: [String: String] = moveMode != nil ? [
    "HIPPOCAMPUS_DATA_NAME": "hippocampus-movetest",
    "HIPPOCAMPUS_CLAUDE_DIR": moveHome.appending(path: ".claude").path,
    "CLAUDE_CONFIG_DIR": moveHome.appending(path: ".claude").path,
    "XDG_CONFIG_HOME": moveHome.appending(path: ".config").path,
    "HIPPOCAMPUS_UPDATE_URL": "file:///nonexistent/latest.json",   // no request to GitHub from tests
] : [
    "HIPPOCAMPUS_DATA_NAME": "hippocampus-uitest",
    "HIPPOCAMPUS_CLAUDE_DIR": claudeDir.path,
    "CLAUDE_CONFIG_DIR": claudeConfig.path,
    "XDG_CONFIG_HOME": xdg.path,
    "HIPPOCAMPUS_UITEST_PICK": repos.path,
    "HIPPOCAMPUS_UPDATE_URL": tmp.appending(path: "latest.json").absoluteString,
]

func launch() -> pid_t? {
    var args = ["open", "-n"]
    for (k, v) in env.sorted(by: { $0.key < $1.key }) { args += ["--env", "\(k)=\(v)"] }
    sh(args + [app.path])
    _ = wait(15) { !running().isEmpty }
    return running().first?.processIdentifier
}

// MARK: accessibility

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func all(_ e: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    depth > 30 ? [] : [e] + children(e).flatMap { all($0, depth: depth + 1) }
}
func ident(_ e: AXUIElement) -> String? { attr(e, kAXIdentifierAttribute) as? String }
func title(_ e: AXUIElement) -> String? { attr(e, kAXTitleAttribute) as? String }
func role(_ e: AXUIElement) -> String? { attr(e, kAXRoleAttribute) as? String }
func press(_ e: AXUIElement) { AXUIElementPerformAction(e, kAXPressAction as CFString) }

var pid: pid_t = 0
var axApp: AXUIElement { AXUIElementCreateApplication(pid) }
func windows() -> [AXUIElement] { attr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? [] }
func window(_ name: String) -> AXUIElement? { windows().first { title($0) == name } }
func find(_ id: String, in w: AXUIElement? = nil) -> AXUIElement? {
    (w.map { [$0] } ?? windows()).flatMap { all($0) }.first { ident($0) == id }
}
func texts(_ w: AXUIElement) -> [String] {
    all(w).filter { role($0) == "AXStaticText" }.compactMap { attr($0, kAXValueAttribute) as? String }
}
func button(_ name: String) -> AXUIElement? {
    windows().flatMap { all($0) }.first { role($0) == "AXButton" && title($0) == name }
}
func label(_ id: String) -> String? {
    guard let e = find(id) else { return nil }
    return (attr(e, kAXTitleAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 }
        ?? all(e).compactMap { attr($0, kAXValueAttribute) as? String }.first
        ?? attr(e, kAXDescriptionAttribute) as? String
}
func isOn(_ id: String) -> Bool { (find(id).flatMap { attr($0, kAXValueAttribute) } as? NSNumber)?.boolValue ?? false }
func enabled(_ id: String) -> Bool { (find(id).flatMap { attr($0, kAXEnabledAttribute) } as? Bool) ?? false }

/// The menu-bar menu's item titles, or presses the one named `press`.
func menu(press item: String? = nil) -> [String] {
    guard let bar = attr(axApp, "AXExtrasMenuBar") as AnyObject?, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return [] }
    let extras = children(bar as! AXUIElement)
    guard let status = extras.first else { return [] }
    press(status)
    sleep(0.5)
    let items = all(status).filter { role($0) == "AXMenuItem" }
    let names = items.compactMap(title)
    if let item, let e = items.first(where: { title($0) == item }) {
        press(e)
    } else {
        AXUIElementPerformAction(status, kAXCancelAction as CFString)
        if let m = children(status).first { AXUIElementPerformAction(m, kAXCancelAction as CFString) }
    }
    sleep(0.3)
    return names
}

/// The frontmost ordinary on-screen window's owner.
func frontOwner() -> pid_t? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.first { ($0[kCGWindowLayer as String] as? Int) == 0 }?[kCGWindowOwnerPID as String] as? pid_t
}

func json(_ url: URL) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
}
func api(_ method: String, _ path: String, _ body: [String: Any]? = nil) -> [String: Any] {
    let token = sh([app.appending(path: "Contents/MacOS/Hippocampus").path, "token"], env: env).1
        .trimmingCharacters(in: .whitespacesAndNewlines)
    var args = ["curl", "-s", "-m", "10", "-X", method, "-H", "@-"]
    if let body {
        args += ["-H", "Content-Type: application/json", "-d",
                 String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self)]
    }
    let (_, out) = sh(args + ["http://127.0.0.1:18765\(path)"], input: "Authorization: Bearer \(token)\n")
    return (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] ?? [:]
}
func indexed() -> [[String: Any]] { api("GET", "/repos")["indexed"] as? [[String: Any]] ?? [] }
func rules() -> Int {
    let s = json(claudeConfig.appending(path: "settings.json"))
    return ((s["permissions"] as? [String: Any])?["allow"] as? [String] ?? [])
        .filter { $0.hasPrefix("mcp__plugin_hippocampus_hippocampus__") }.count
}
func setupChoices() -> [String: Any] { json(root.appending(path: "setup.json")) }

// MARK: moving a Docker install, through the windows

func dockerServices() -> String {
    sh(["docker", "ps", "-a", "--filter", "label=com.docker.compose.project=hippocampus-movetest",
        "--format", "{{.Label \"com.docker.compose.service\"}} {{.State}}"]).1
}

if moveMode == "move" {
    step("Moving the Docker install (setup window)")
    guard let p = launch() else { print("  FAIL  the app didn't start"); exit(1) }
    pid = p
    check(wait(20) { window("Set Up hippocampus") != nil }, "the setup window opens")
    check(wait(60) { find("firstrun.dockerInfo") != nil }, "it explains the move")
    check(wait(30) { enabled("firstrun.setUp") }, "Docker is running, so it can go ahead")
    check(label("firstrun.setUp") == "Move and Set Up", "the button says Move and Set Up")
    check(find("folder.remove.repos") != nil, "the Docker install's folder is filled in")
    check(isOn("firstrun.allowTools"), "and its choice to allow the everyday tools")
    if isOn("firstrun.startAtLogin"), let t = find("firstrun.startAtLogin") { press(t) }
    check(wait(3) { !isOn("firstrun.startAtLogin") }, "Start at Login switched off (keeps the real Login Items as they are)")
    if let b = find("firstrun.setUp") { press(b) }
    let finished = wait(300) { find("firstrun.done") != nil || find("firstrun.error") != nil }
    check(finished && find("firstrun.done") != nil, "the move finishes" + (label("firstrun.error").map { ": \($0)" } ?? ""))
    let shown = window("Set Up hippocampus").map(texts) ?? []
    check(shown.contains { $0.contains("the counts match") }, "it says the copy's counts match")
    check(shown.contains { $0.contains("Search works here now") }, "it says search works")
    check(find("firstrun.removeDocker") != nil, "it offers to remove the Docker install")
    check(dockerServices().contains("server exited"), "Docker's server is stopped")
    if let d = find("firstrun.done") { press(d) }
    _ = menu(press: "Quit hippocampus")
    check(wait(20) { running().isEmpty } && wait(10) { leftovers() == 0 }, "quits cleanly")
} else if moveMode == "remove-docker" {
    step("Removing the Docker install (Settings)")
    guard let p = launch() else { print("  FAIL  the app didn't start"); exit(1) }
    pid = p
    check(wait(30) { menu().contains("hippocampus is running") }, "the moved app starts on its own")
    _ = menu(press: "Settings…")
    check(wait(5) { find("settings.removeDocker") != nil }, "Settings offers to remove the Docker install")
    if let b = find("settings.removeDocker") { press(b) }
    check(wait(5) { button("Remove") != nil }, "it asks first")
    if let b = button("Remove") { press(b) }
    check(wait(60) { label("settings.message")?.contains("Removed its") ?? false }, "it says what it removed")
    check(dockerServices().isEmpty, "the Docker install's containers are gone")
    check(!wait(2) { find("settings.removeDocker") == nil ? false : true }, "Settings no longer offers it")
    _ = menu(press: "Quit hippocampus")
    check(wait(20) { running().isEmpty } && wait(10) { leftovers() == 0 }, "quits cleanly")
}
if moveMode != nil {
    exit(failures == 0 ? 0 : 1)
}

// MARK: the test

step("First run")
guard let p = launch() else { print("  FAIL  the app didn't start"); exit(1) }
pid = p
check(wait(20) { window("Set Up hippocampus") != nil }, "the setup window opens on first launch")
check(wait(60) { enabled("firstrun.setUp") }, "the checks pass and Set Up is enabled")
if let add = find("folder.add") { press(add) }
check(wait(5) { find("folder.remove.repos") != nil }, "Add Folder adds the folder")
if isOn("firstrun.startAtLogin"), let t = find("firstrun.startAtLogin") { press(t) }
check(wait(3) { !isOn("firstrun.startAtLogin") }, "Start at Login switched off (keeps the real Login Items as they are)")
check(isOn("firstrun.allowTools"), "everyday tools allowed by default")
if let b = find("firstrun.setUp") { press(b) }
let finished = wait(300) { find("firstrun.done") != nil || find("firstrun.error") != nil }
check(finished && find("firstrun.done") != nil, "Set Up finishes" + (label("firstrun.error").map { ": \($0)" } ?? ""))
let choices = setupChoices()
check(choices["done"] as? Bool == true, "setup.json says done")
check((choices["folders"] as? [String]) == [repos.path], "setup.json has the folder")
let (_, plugins) = sh(["claude", "plugin", "list"], env: ["CLAUDE_CONFIG_DIR": claudeConfig.path])
check(plugins.contains("hippocampus@hippocampus"), "the plugin is installed in the test Claude config")
check(rules() == 9, "9 tool permission rules in the test Claude config")
let conf = (try? String(contentsOf: xdg.appending(path: "hippocampus/config"), encoding: .utf8)) ?? ""
check(conf.contains("APP=1") && conf.contains("URL=http://127.0.0.1:18765"), "the hooks' config says the app runs the server")
check(!fm.fileExists(atPath: root.appending(path: "token").path), "no token file: the token is in the keychain")
let (_, tokenOut) = sh([app.appending(path: "Contents/MacOS/Hippocampus").path, "token"], env: env)
check(tokenOut.trimmingCharacters(in: .whitespacesAndNewlines).count == 64, "the token reads back from the keychain")
let link = root.appending(path: "memory/notes-memory")
check((try? fm.destinationOfSymbolicLink(atPath: link.path)) == outsideMemory.path,
      "memory outside ~/.claude is linked for the collector (as notes-memory)")
if let d = find("firstrun.done") { press(d) }
check(wait(5) { window("Set Up hippocampus") == nil }, "Done closes the setup window")

step("Menu")
var items: [String] = []
_ = wait(30) { items = menu(); return items.contains("hippocampus is running") }
check(items.contains("hippocampus is running"), "the menu says it's running")
check(items.contains("Settings…") && items.contains("Quit hippocampus"), "the menu has Settings… and Quit")
sh(["open", "-a", "Finder"])
sleep(0.5)
_ = menu(press: "Settings…")
check(wait(3) { window("hippocampus Settings") != nil }, "Settings… opens Settings on the first click")
check(wait(2) { frontOwner() == pid }, "the Settings window is in front of other apps")

step("Update check")
check(wait(10) { menu().contains("Update Available: 99.0.0…") }, "the menu offers a newer release")

step("Settings")
check(!wait(1.5) { find("settings.message") != nil }, "no message when Settings opens")
_ = api("POST", "/repos/add", ["path": alpha.path])
check(wait(60) { indexed().first.map { ($0["sections"] as? Int ?? 0) > 0 } ?? false }, "alpha-repo indexed (through the server)")
if let r = find("folder.remove.repos") { press(r) }
check(wait(5) { button("Keep in Index") != nil }, "removing a folder with an indexed repo asks")
if let k = button("Keep in Index") { press(k) }
check(wait(5) { label("settings.message")?.contains("Kept 1 repo") ?? false }, "Keep in Index says what it kept")
check((setupChoices()["folders"] as? [String])?.isEmpty ?? false, "the folder is gone from setup.json")
check((indexed().first?["status"] as? String)?.hasPrefix("kept") ?? false, "the repo is kept in the index, not updated")
check(wait(8) { find("settings.message") == nil }, "the message fades")
if let a = find("folder.add") { press(a) }
check(wait(5) { label("settings.message") == "Folders saved." }, "adding the folder back says Folders saved.")
check(wait(10) { (indexed().first?["status"] as? String) == "indexed" }, "the repo is reachable again")
if let r = find("folder.remove.repos") { press(r) }
check(wait(5) { button("Remove from Index") != nil }, "removing it again asks again")
if let rm = button("Remove from Index") { press(rm) }
check(wait(5) { label("settings.message")?.contains("Removed 1 repo") ?? false }, "Remove from Index says what it removed")
check(wait(5) { indexed().isEmpty }, "the repo is out of the index")
check(fm.fileExists(atPath: alpha.appending(path: "README.md").path), "the repo's files are untouched")
if let t = find("settings.allowTools") { press(t) }
check(wait(5) { rules() == 0 }, "turning off the everyday tools removes the rules")
if let t = find("settings.allowTools") { press(t) }
check(wait(5) { rules() == 9 }, "turning them on adds them back")
check(isOn("settings.checkUpdates"), "update checks are on by default")
if let t = find("settings.checkUpdates") { press(t) }
check(wait(5) { !menu().contains("Update Available: 99.0.0…") }, "turning them off drops the offer")
if let t = find("settings.checkUpdates") { press(t) }   // as it was: the setting is shared with a real install
check(wait(10) { menu().contains("Update Available: 99.0.0…") }, "turning them on checks again")
func stored(_ source: String) -> Int {
    ((api("GET", "/status")["stored"] as? [String: Any])?[source] as? [String: Any])?["items"] as? Int ?? 0
}
check(wait(60) { stored("memory") >= 1 }, "that memory is collected")
step("Forget a conversation")
check(wait(60) { stored("conversation") >= 2 }, "the test conversation was collected (2 exchanges)")
if let f = find("settings.forget") { press(f) }
check(wait(5) { window("Forget a Conversation") != nil }, "Forget a Conversation… opens its window")
check(wait(10) { find("forget.button.\(sid)") != nil }, "the test conversation is listed")
check(window("Forget a Conversation").map(texts)?.contains { $0.contains("tune the harpsichord") } ?? false, "it shows what was typed first")
/// Puts text in a field as typing would. Built for macOS 15, SwiftUI's
/// binding only notices a value set through accessibility once a key
/// arrives, so a space and a delete follow (the text ends up the same).
func type(_ text: String, into e: AXUIElement) {
    AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, text as CFString)
    for key: CGKeyCode in [49, 51] {
        for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)?.postToPid(pid) }
    }
}
if let s = find("forget.search") {
    type("nothing like this", into: s)
    check(wait(3) { find("forget.button.\(sid)") == nil }, "search filters the list")
    type("harpsichord", into: s)
    check(wait(3) { find("forget.button.\(sid)") != nil }, "search finds it by what was typed")
}
if let b = find("forget.button.\(sid)") { press(b) }
check(wait(5) { button("Forget") != nil }, "Forget… asks first")
let trashBox = windows().flatMap { all($0) }.first { role($0) == "AXCheckBox" && (title($0) ?? "").contains("Trash") }
check(trashBox != nil, "it offers to move the transcript to the Trash (left off here)")
if let b = button("Forget") { press(b) }
check(wait(10) { label("forget.message")?.contains("2 exchanges deleted") ?? false }, "it says 2 exchanges were deleted")
check(wait(5) { find("forget.done.\(sid)") != nil }, "the row now says Forgotten")
let forgottenList = sh(["curl", "-s", "-H", "@-", "http://127.0.0.1:18765/forgotten"],
                       input: "Authorization: Bearer \(sh([app.appending(path: "Contents/MacOS/Hippocampus").path, "token"], env: env).1.trimmingCharacters(in: .whitespacesAndNewlines))\n").1
check(forgottenList.contains(sid), "the server lists it as forgotten")
check(stored("conversation") == 0, "its exchanges are gone from hippocampus")
check(fm.fileExists(atPath: transcript.path), "the transcript file is still there (Trash wasn't ticked)")
if let w = window("Forget a Conversation"), let close = attr(w, kAXCloseButtonAttribute) { press(close as! AXUIElement) }

step("New conversations are collected right away")
// The collector's own pass is every 5 minutes; the app's watcher should
// ask for a run within about half a minute of a new transcript.
let sid2 = "0badc0de-2222-4222-8333-444455556666"
let second = lines.map { l -> [String: Any] in
    var l = l
    if l["sessionId"] != nil { l["sessionId"] = sid2 }
    l["uuid"] = "2-" + (l["uuid"] as? String ?? "")
    if var m = l["message"] as? [String: Any], m["role"] as? String == "user" {
        m["content"] = (m["content"] as? String ?? "") == "And the bass strings?" ? "What about the pedals?" : "Which wax works on the canoe paddles?"
        l["message"] = m
    }
    return l
}
let t0 = Date()
try second.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
    .joined(separator: "\n").appending("\n").write(to: convo.appending(path: "\(sid2).jsonl"), atomically: true, encoding: .utf8)
check(wait(60) { stored("conversation") >= 2 }, "a new transcript is collected without waiting for the 5-minute pass")
print("        (\(Int(Date().timeIntervalSince(t0))) s)")

if let w = window("hippocampus Settings"), let close = attr(w, kAXCloseButtonAttribute) {
    press(close as! AXUIElement)
}
check(wait(3) { window("hippocampus Settings") == nil }, "Settings closes")
_ = menu(press: "Settings…")
check(wait(3) { window("hippocampus Settings") != nil }, "Settings reopens")
check(!wait(1.5) { find("settings.message") != nil }, "no message when it reopens")
if let b = find("settings.setUpAgain") { press(b) }
check(wait(60) { label("settings.message")?.contains("Start a new Claude Code session") ?? false },
      "Set Up Claude Code Again works")

step("Reopening and quitting")
// With the test's settings: if the app weren't running any more, a bare
// open would start a copy on the default data folder.
var reopen = ["open"]
for (k, v) in env.sorted(by: { $0.key < $1.key }) { reopen += ["--env", "\(k)=\(v)"] }
sh(reopen + [app.path])
check(wait(5) { window("hippocampus") != nil }, "opening the app again shows the status window")
_ = menu(press: "Quit hippocampus")
check(wait(20) { running().isEmpty }, "Quit quits")
check(wait(10) { leftovers() == 0 }, "nothing left running (Postgres, server, collector)" + (lastLeftovers.isEmpty ? "" : ": " + lastLeftovers.replacingOccurrences(of: "\n", with: " | ").prefix(300)))

step("Second launch")
if let p2 = launch() { pid = p2 }
check(!wait(4) { window("Set Up hippocampus") != nil }, "no setup window once set up")
check(wait(30) { menu().contains("hippocampus is running") }, "it starts on its own")
_ = menu(press: "Quit hippocampus")
_ = wait(20) { running().isEmpty }
check(wait(10) { leftovers() == 0 }, "quits cleanly again" + (lastLeftovers.isEmpty ? "" : ": " + lastLeftovers.replacingOccurrences(of: "\n", with: " | ").prefix(300)))

if !keep {
    sh([app.appending(path: "Contents/MacOS/Hippocampus").path, "delete-token"], env: env)
    try? fm.removeItem(at: root)
    try? fm.removeItem(at: tmp)
}
print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) failed.")
exit(failures == 0 ? 0 : 1)
