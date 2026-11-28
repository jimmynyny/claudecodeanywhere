// Claude Code Anywhere: menu bar status icon.
//
// Shows whether this Mac's CCA agent, Claude login and Orchestrator are healthy, and offers
// the fixes that need someone at the Mac: sign in to Claude again, accept Remote Control,
// restart the Orchestrator, restart the agent. It only talks to the agent on 127.0.0.1.
//
// Built by scripts/install-menubar.sh (swiftc, no Xcode project). Run with --print-state to
// print the state it would show and exit, which is how the build is checked without a screen.

import AppKit

let agentLabel = "com.claudecodeanywhere.agent"
let home = FileManager.default.homeDirectoryForCurrentUser
let appSupport = home.appendingPathComponent("Library/Application Support/ClaudeCodeAnywhere")
let logDir = home.appendingPathComponent("Library/Logs/ClaudeCodeAnywhere")
let agentPlist = home.appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")

func agentPort() -> Int {
    if let env = ProcessInfo.processInfo.environment["CCA_PORT"], let p = Int(env) { return p }
    if let data = try? Data(contentsOf: appSupport.appendingPathComponent("config.json")),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let p = json["port"] as? Int { return p }
    return 7777
}

enum Level: Int { case ok, warning, problem }

/// What the icon and the menu show, worked out from the agent's /api/status answer.
struct State {
    var level: Level = .problem
    var headline = "Checking…"
    var machine = ""
    var agentUp = false
    var loggedIn = false
    var loginLine = ""
    var orchestratorLine = ""
    var orchestratorLink: String?
    var orchestratorUp = false
    var needsRemoteControl = false
    var warnings: [String] = []
    var versionLine = ""

    static func agentDown() -> State {
        var s = State()
        s.headline = "The CCA agent is not running"
        s.orchestratorLine = "Orchestrator: unknown (agent is down)"
        return s
    }

    static func from(_ j: [String: Any]) -> State {
        var s = State()
        s.agentUp = true
        s.machine = j["machine"] as? String ?? ""
        let login = j["login"] as? [String: Any] ?? [:]
        s.loggedIn = login["loggedIn"] as? Bool ?? false
        s.warnings = j["warnings"] as? [String] ?? []
        s.needsRemoteControl = s.warnings.contains { $0.contains("Remote Control has not been enabled") }

        if s.loggedIn {
            var line = "Claude login: " + (login["email"] as? String ?? "signed in")
            if let iso = login["expiresAt"] as? String, let date = parseISO(iso) {
                let days = Int((date.timeIntervalSinceNow / 86_400).rounded(.down))
                let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none
                line += days >= 0 ? " (valid until \(f.string(from: date)))" : " (expired \(f.string(from: date)))"
            }
            s.loginLine = line
        } else {
            s.loginLine = "Claude login: signed out"
        }

        if let o = j["orchestrator"] as? [String: Any] {
            s.orchestratorUp = true
            s.orchestratorLink = o["link"] as? String
            s.orchestratorLine = "Orchestrator: running"
        } else {
            s.orchestratorLine = "Orchestrator: not running"
        }

        if let v = j["version"] as? [String: Any] {
            let commit = (v["commit"] as? String ?? "").prefix(7)
            let behind = v["behind"] as? Int ?? 0
            s.versionLine = "CCA \(j["agentVersion"] as? String ?? "") (\(commit))" + (behind > 0 ? ", update available" : "")
        }

        let uptime = j["agentUptimeSec"] as? Int ?? 0
        let failures = (j["supervisorProblems"] as? [[String: Any]] ?? []).contains { ($0["key"] as? String) == "orchestrator" }
        if !s.loggedIn {
            s.level = .problem; s.headline = "Claude is signed out on this Mac"
        } else if s.needsRemoteControl {
            s.level = .problem; s.headline = "Remote Control has not been enabled on this Mac"
        } else if !s.orchestratorUp && !failures && uptime < 120 {
            s.level = .warning; s.headline = "The Orchestrator is starting"
            s.orchestratorLine = "Orchestrator: starting"
        } else if !s.orchestratorUp {
            s.level = .problem; s.headline = "The Orchestrator is not running"
        } else if !s.warnings.isEmpty {
            s.level = .warning; s.headline = s.warnings.count == 1 ? "1 warning" : "\(s.warnings.count) warnings"
        } else {
            s.level = .ok; s.headline = "Everything is running"
        }
        return s
    }
}

func parseISO(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

/// Calls the agent. The completion handler runs on the main queue.
func agentRequest(_ method: String, _ path: String, timeout: TimeInterval, done: @escaping ([String: Any]?, Int) -> Void) {
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(agentPort())\(path)")!)
    req.httpMethod = method
    req.timeoutInterval = timeout
    req.cachePolicy = .reloadIgnoringLocalCacheData
    URLSession.shared.dataTask(with: req) { data, resp, _ in
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        DispatchQueue.main.async { done(json, code) }
    }.resume()
}

@discardableResult
func run(_ tool: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

/// Runs a short script in a new Terminal window. Sign-in and the Remote Control acceptance
/// both need a real terminal in the desktop session, which is also where the login keychain is.
func runInTerminal(name: String, script: String) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cca-menubar", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("\(name).command")
    let text = "#!/bin/bash\nexport PATH=\"/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH\"\nclear\n" + script + "\n"
    do {
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        NSWorkspace.shared.open(file)
    } catch {
        notify("Could not open Terminal", error.localizedDescription)
    }
}

func notify(_ title: String, _ body: String) {
    let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
    DispatchQueue.global().async {
        run("/usr/bin/osascript", ["-e", "display notification \"\(esc(body))\" with title \"\(esc(title))\""])
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    var state = State()
    var misses = 0
    var busy: String?
    var timer: Timer?
    var lastNotified: Level = .ok
    var firstResult = true

    func applicationDidFinishLaunching(_ note: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        render()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.refresh() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    func refresh() {
        agentRequest("GET", "/api/status?quiet=1", timeout: 15) { [weak self] json, code in
            guard let self else { return }
            if let json, code == 200 {
                self.misses = 0
                self.state = State.from(json)
            } else {
                // One missed poll is normal while the agent restarts; report it on the second.
                self.misses += 1
                if self.misses < 2 && self.state.agentUp { return }
                self.state = State.agentDown()
            }
            self.announceIfWorse()
            self.render()
        }
    }

    func announceIfWorse() {
        let level = state.level
        if !firstResult && level == .problem && lastNotified != .problem {
            notify("Claude Code Anywhere", state.headline + ". Click the CCA icon in the menu bar to fix it.")
        }
        firstResult = false
        lastNotified = level
    }

    func render() {
        let (symbol, color): (String, NSColor?) = {
            switch state.level {
            case .ok: return ("dot.radiowaves.left.and.right", nil)
            case .warning: return ("dot.radiowaves.left.and.right", .systemYellow)
            case .problem: return ("exclamationmark.triangle.fill", .systemRed)
            }
        }()
        if let button = item.button {
            var image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Claude Code Anywhere: \(state.headline)")
            if let color, let tinted = image?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color])) {
                image = tinted
                image?.isTemplate = false
            } else {
                image?.isTemplate = true
            }
            button.image = image
            if image == nil { button.title = state.level == .ok ? "CCA" : "CCA!" }
            button.toolTip = "Claude Code Anywhere: \(state.headline)"
        }

        menu.removeAllItems()
        let title = state.machine.isEmpty ? "Claude Code Anywhere" : "Claude Code Anywhere on \(state.machine)"
        addInfo(title, bold: true)
        addInfo(busy ?? state.headline)
        menu.addItem(.separator())
        addInfo(state.orchestratorLine)
        if state.agentUp { addInfo(state.loginLine) }
        for w in state.warnings where !w.contains("Claude Code is not logged in") { addInfo("⚠︎ " + w) }
        menu.addItem(.separator())

        if !state.agentUp {
            addAction("Start the Agent", #selector(restartAgent))
        } else {
            if state.orchestratorLink != nil { addAction("Open the Orchestrator", #selector(openOrchestrator)) }
            addAction(state.loggedIn ? "Sign In to Claude Again…" : "Sign In to Claude…", #selector(signIn))
            if state.needsRemoteControl { addAction("Enable Remote Control…", #selector(enableRemoteControl)) }
            addAction(state.orchestratorUp ? "Restart the Orchestrator" : "Start the Orchestrator", #selector(restartOrchestrator), enabled: state.loggedIn && busy == nil)
            addAction("Restart the Agent", #selector(restartAgent), enabled: busy == nil)
        }
        menu.addItem(.separator())
        addAction("Open the Logs Folder", #selector(openLogs))
        if !state.versionLine.isEmpty { addInfo(state.versionLine) }
        addAction("Quit the Menu Bar Icon", #selector(quit))
    }

    func addInfo(_ text: String, bold: Bool = false) {
        let limit = 86
        let shown = text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
        let it = NSMenuItem(title: shown, action: nil, keyEquivalent: "")
        it.isEnabled = false
        if text.count > limit { it.toolTip = text }
        if bold { it.attributedTitle = NSAttributedString(string: shown, attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)]) }
        menu.addItem(it)
    }

    func addAction(_ title: String, _ action: Selector, enabled: Bool = true) {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        it.isEnabled = enabled
        menu.addItem(it)
    }

    func setBusy(_ text: String?) { busy = text; render() }

    @objc func openOrchestrator() {
        if let link = state.orchestratorLink, let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }

    @objc func openLogs() { NSWorkspace.shared.open(logDir) }

    @objc func signIn() {
        let port = agentPort()
        runInTerminal(name: "Sign in to Claude", script: """
        echo "Claude Code Anywhere: signing this Mac in to Claude."
        echo "A browser window opens. Sign in with the same claude.ai account as on your other Macs."
        echo
        claude auth login
        echo
        if claude auth status --json 2>/dev/null | grep -q '"loggedIn": *true'; then
          echo "Signed in. Telling the CCA agent to start the Orchestrator…"
          curl -s -m 120 -X POST http://127.0.0.1:\(port)/api/recheck >/dev/null && echo "Done. The Orchestrator returns to your session list within a minute."
        else
          echo "Still signed out. Run this again from the CCA menu bar icon."
        fi
        echo
        echo "You can close this window."
        """)
    }

    @objc func enableRemoteControl() {
        let port = agentPort()
        runInTerminal(name: "Enable Remote Control", script: """
        echo "Claude Code Anywhere: Claude Code asks once per Mac before it serves sessions remotely."
        echo "A test server starts now. Answer y if it asks 'Enable Remote Control?', wait for 'Connected',"
        echo "then press Ctrl-C."
        echo
        D=$(mktemp -d /tmp/cca-rc-check.XXXX)
        (cd "$D" && claude remote-control --name "CCA setup check" --spawn=session)
        rm -rf "$D"
        echo
        echo "Telling the CCA agent to start the Orchestrator…"
        curl -s -m 120 -X POST http://127.0.0.1:\(port)/api/recheck >/dev/null && echo "Done."
        echo "You can close this window."
        """)
    }

    @objc func restartOrchestrator() {
        setBusy("Restarting the Orchestrator…")
        agentRequest("POST", "/api/orchestrator/restart", timeout: 150) { [weak self] json, code in
            guard let self else { return }
            self.busy = nil
            if code == 200 {
                notify("Claude Code Anywhere", "The Orchestrator was restarted. Its conversation is kept.")
            } else {
                notify("The Orchestrator did not restart", json?["error"] as? String ?? "The agent did not answer. Try Restart the Agent.")
            }
            self.refresh()
            self.render()
        }
    }

    @objc func restartAgent() {
        setBusy("Restarting the agent…")
        DispatchQueue.global().async {
            let domain = "gui/\(getuid())"
            var status = run("/bin/launchctl", ["kickstart", "-k", "\(domain)/\(agentLabel)"])
            if status != 0 {
                // Not loaded (for example after an uninstall or a failed login item): load it, then start it.
                run("/bin/launchctl", ["bootstrap", domain, agentPlist.path])
                status = run("/bin/launchctl", ["kickstart", "-k", "\(domain)/\(agentLabel)"])
            }
            let ok = status == 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                self.busy = nil
                if !ok {
                    let missing = !FileManager.default.fileExists(atPath: agentPlist.path)
                    notify("The agent did not start", missing ? "CCA's launchd job is not installed. Run scripts/install-agent.sh in the CCA folder." : "launchctl could not start it. See the logs folder.")
                }
                self.misses = 0
                self.refresh()
                self.render()
            }
        }
    }

    @objc func quit() { NSApp.terminate(nil) }
}

if CommandLine.arguments.contains("--print-state") {
    // Used by the build script and by tests: no window server needed.
    let sem = DispatchSemaphore(value: 0)
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(agentPort())/api/status?quiet=1")!)
    req.timeoutInterval = 15
    URLSession.shared.dataTask(with: req) { data, _, _ in
        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let s = json.map(State.from) ?? State.agentDown()
        print("level=\(s.level) headline=\(s.headline)")
        print(s.orchestratorLine)
        if s.agentUp { print(s.loginLine) }
        s.warnings.forEach { print("warning: \($0)") }
        sem.signal()
    }.resume()
    sem.wait()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
