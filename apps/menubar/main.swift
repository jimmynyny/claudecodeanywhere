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

/// One conversation that runs on a Mac.
struct SessionRow {
    var project: String
    var name: String
    var link: String?
    var status: String?
    var waitingFor: String?
    var title = ""

    var waiting: Bool { waitingFor != nil }

    /// Rows for the menu, sorted by title. A project with one conversation is shown by its
    /// folder name; when it has several, each also shows what tells it apart.
    static func list(_ raw: [[String: Any]], machine: String) -> [SessionRow] {
        var rows = raw.map { j in
            SessionRow(project: j["project"] as? String ?? "?", name: j["name"] as? String ?? "",
                       link: j["link"] as? String, status: j["status"] as? String, waitingFor: j["waitingFor"] as? String)
        }
        var perProject: [String: Int] = [:]
        for r in rows { perProject[r.project.lowercased(), default: 0] += 1 }
        for i in rows.indices {
            let r = rows[i]
            if perProject[r.project.lowercased()] == 1 { rows[i].title = r.project; continue }
            // Strip what every CCA name carries, then the project name itself.
            var detail = r.name
            if detail.hasPrefix("CCA ") { detail.removeFirst(4) }
            if detail.hasSuffix(" (\(machine))") { detail.removeLast(machine.count + 3) }
            let keyed = { (t: String) in t.lowercased().filter { $0.isLetter || $0.isNumber } }
            if keyed(detail).hasPrefix(keyed(r.project)) {
                var rest = Substring(detail)
                var need = keyed(r.project).count
                while need > 0, let c = rest.first { if c.isLetter || c.isNumber { need -= 1 }; rest.removeFirst() }
                detail = rest.trimmingCharacters(in: CharacterSet(charactersIn: " :-_."))
            }
            rows[i].title = detail.isEmpty ? r.project : "\(r.project): \(detail)"
        }
        return rows.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var statusText: String {
        if let waitingFor { return "Waiting on you: \(waitingFor)" }
        switch status {
        case "busy": return "Working"
        case "shell": return "Running a command"
        case "idle": return "Idle"
        case .none: return "Ready; no conversation open yet"
        default: return status ?? ""
        }
    }
}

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
    var sessions: [SessionRow] = []
    var waitingCount: Int { sessions.filter { $0.waiting }.count }

    static func agentDown(alive: Bool = false) -> State {
        var s = State()
        s.headline = alive ? "The CCA agent is running, but its checks are not answering" : "The CCA agent is not answering"
        s.orchestratorLine = "Orchestrator: unknown (the agent gives no status)"
        return s
    }

    static func from(_ j: [String: Any]) -> State {
        var s = State()
        s.agentUp = true
        s.machine = j["machine"] as? String ?? ""
        let login = j["login"] as? [String: Any] ?? [:]
        s.loggedIn = login["loggedIn"] as? Bool ?? false
        s.warnings = j["warnings"] as? [String] ?? []
        s.sessions = SessionRow.list(j["sessionList"] as? [[String: Any]] ?? [], machine: s.machine)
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

/// Another Mac in the cluster, as this Mac's agent last saw it.
struct Peer {
    var machine: String
    var online: Bool
    var reachable: Bool
    var error: String?
    var lastSeen: Date?
    var state: State?

    init(_ j: [String: Any]) {
        machine = j["machine"] as? String ?? "?"
        online = j["online"] as? Bool ?? false
        reachable = j["reachable"] as? Bool ?? false
        error = j["error"] as? String
        if let ms = j["lastSeen"] as? Double { lastSeen = Date(timeIntervalSince1970: ms / 1000) }
        if let st = j["status"] as? [String: Any] { state = State.from(st) }
    }

    /// A Mac that is asleep or off is shown but does not change the icon; one that is connected
    /// and whose agent does not answer is a problem.
    var level: Level? {
        if let state, reachable { return state.level }
        return online ? .problem : nil
    }

    var summary: String {
        if let state, reachable, state.level == .ok {
            let n = state.sessions.count, w = state.waitingCount
            return (n == 1 ? "1 session" : "\(n) sessions") + (w > 0 ? ", \(w) waiting on you" : "")
        }
        if let state, reachable { return state.level == .ok ? "running" : state.headline.replacingOccurrences(of: " on this Mac", with: "") }
        if online { return "the CCA agent is not answering" }
        guard let lastSeen else { return "offline" }
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .full
        return "offline, last seen \(f.localizedString(for: lastSeen, relativeTo: Date()))"
    }
}

/// Where CCA is installed, read from the agent's launchd job.
func installFolder() -> String? {
    guard let plist = NSDictionary(contentsOf: agentPlist), let args = plist["ProgramArguments"] as? [String], args.count > 1 else { return nil }
    return args[1].components(separatedBy: "/packages/agent/").first
}

/// macOS guards Documents, Desktop and Downloads with a permission prompt, and iCloud can
/// remove the local copies of files there. Either can block an agent that nobody is watching.
func riskyInstallNote() -> String? {
    guard let folder = installFolder() else { return nil }
    for name in ["Documents", "Desktop", "Downloads"] where folder.hasPrefix(home.appendingPathComponent(name).path + "/") {
        return "CCA is installed under \(name). macOS can block or offload files there; moving it elsewhere may fix this."
    }
    return nil
}

func logLine(_ text: String) {
    print("\(ISO8601DateFormatter().string(from: Date())) \(text)")
    fflush(stdout)
}

func parseISO(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

/// Calls the agent. The completion handler runs on the main queue.
func agentRequest(_ method: String, _ path: String, body: [String: Any]? = nil, timeout: TimeInterval, done: @escaping ([String: Any]?, Int) -> Void) {
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(agentPort())\(path)")!)
    req.httpMethod = method
    if let body {
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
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
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var state = State()
    var peers: [Peer] = []
    var clusterProblem: String?
    var peerLevels: [String: Level] = [:]
    /// Just launched or just woke up: the network may still be coming back, so nothing is shown
    /// as wrong yet. The icon shows that CCA is checking, and the menu is refreshed more often.
    var settlingUntil = Date().addingTimeInterval(60)
    var agentSettling = false
    var settling: Bool { Date() < settlingUntil || agentSettling }
    var fastTimer: Timer?
    /// Watchdog: the agent is restarted when it has given no sign of life for a few minutes.
    var pingOK = true
    var silentSince: Date?
    var lastAutoRestart: Date?
    var autoRestarts = 0
    let silenceBeforeRestart: TimeInterval = 180
    let restartSpacing: TimeInterval = 15 * 60
    let maxAutoRestarts = 3
    var gaveUp: Bool { autoRestarts >= maxAutoRestarts && silentSince != nil }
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
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.settlingUntil = Date().addingTimeInterval(90)
            self?.render()
            self?.refresh()
        }
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.watchdog() }
        watchdog()
        fastTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.settling else { return }
            self.refresh()
        }
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    func refresh() {
        agentRequest("GET", "/api/cluster?quiet=1", timeout: 20) { [weak self] json, code in
            guard let self else { return }
            if let json, code == 200, let own = json["selfStatus"] as? [String: Any] {
                self.misses = 0
                self.state = State.from(own)
                self.peers = (json["peers"] as? [[String: Any]] ?? []).map(Peer.init)
                self.clusterProblem = json["problem"] as? String
                self.agentSettling = json["settling"] as? Bool ?? false
                // Everything answered and nothing is wrong: no need to wait out the rest of the period.
                if self.overallLevelNow == .ok && self.clusterProblem == nil && !self.agentSettling { self.settlingUntil = Date() }
            } else {
                // One missed poll is normal while the agent restarts; report it on the second.
                self.misses += 1
                self.agentSettling = false
                if self.misses < 2 && self.state.agentUp { return }
                self.state = State.agentDown(alive: self.pingOK)
                self.peers = []
                self.clusterProblem = nil
            }
            self.announceIfWorse()
            self.render()
        }
    }

    /// Asks the agent the cheapest possible question. An agent that stays silent for three
    /// minutes is restarted, at most three times and fifteen minutes apart; after that the menu
    /// says that it does not start, and a person has to look.
    func watchdog() {
        agentRequest("GET", "/api/ping", timeout: 6) { [weak self] json, code in
            guard let self else { return }
            // Agents older than the watchdog have no /api/ping but still answer, with "no route".
            let alive = code == 200 || code == 404
            self.pingOK = alive
            if alive {
                if self.silentSince != nil { logLine("watchdog: the agent answers again") }
                self.silentSince = nil
                if let last = self.lastAutoRestart, Date().timeIntervalSince(last) > self.restartSpacing * 2 { self.autoRestarts = 0 }
                return
            }
            if self.silentSince == nil { self.silentSince = Date(); logLine("watchdog: the agent did not answer") }
            guard let since = self.silentSince, !self.settling, self.busy == nil else { return }
            let quiet = Date().timeIntervalSince(since)
            let spaced = self.lastAutoRestart.map { Date().timeIntervalSince($0) > self.restartSpacing } ?? true
            guard quiet >= self.silenceBeforeRestart, spaced, self.autoRestarts < self.maxAutoRestarts else { return }
            self.autoRestarts += 1
            self.lastAutoRestart = Date()
            logLine("watchdog: no answer for \(Int(quiet)) s; restarting the agent (attempt \(self.autoRestarts) of \(self.maxAutoRestarts))")
            DispatchQueue.global().async {
                let domain = "gui/\(getuid())"
                var status = run("/bin/launchctl", ["kickstart", "-k", "\(domain)/\(agentLabel)"])
                if status != 0 {
                    run("/bin/launchctl", ["bootstrap", domain, agentPlist.path])
                    status = run("/bin/launchctl", ["kickstart", "-k", "\(domain)/\(agentLabel)"])
                }
                logLine("watchdog: launchctl exit \(status)")
                DispatchQueue.main.async {
                    notify("Claude Code Anywhere", "The CCA agent on this Mac had stopped answering, so it was restarted.")
                    if self.autoRestarts >= self.maxAutoRestarts {
                        notify("The CCA agent does not start", "It was restarted \(self.maxAutoRestarts) times without success. Open the CCA menu for details.")
                    }
                    self.render()
                }
            }
        }
    }

    func announceIfWorse() {
        // While settling, nothing is announced and nothing is remembered as "already bad", so a
        // problem that is still there afterwards is announced then.
        if settling { firstResult = false; return }
        let level = state.level
        if !firstResult && level == .problem && lastNotified != .problem {
            notify("Claude Code Anywhere", state.headline + ". Click the CCA icon in the menu bar to fix it.")
        }
        for peer in peers {
            let now = peer.level ?? .ok
            if !firstResult && now == .problem && peerLevels[peer.machine] != .problem {
                notify("Claude Code Anywhere: \(peer.machine)", peer.summary.prefix(1).uppercased() + peer.summary.dropFirst() + ".")
            }
            peerLevels[peer.machine] = now
        }
        firstResult = false
        lastNotified = level
    }

    /// The icon shows the worst state of any Mac in the cluster.
    var overallLevelNow: Level {
        let all = [state.level] + peers.compactMap { $0.level }
        return all.max { $0.rawValue < $1.rawValue } ?? state.level
    }

    /// While settling, trouble is shown as "checking" (a warning at most), never as a problem.
    var overallLevel: Level { settling && overallLevelNow != .ok ? .warning : overallLevelNow }
    var checking: Bool { settling && (overallLevelNow != .ok || clusterProblem != nil) }

    var overallHeadline: String {
        if checking { return state.agentUp ? "Checking this Mac and the others…" : "Starting up…" }
        if state.level != .ok || overallLevel == .ok { return state.headline }
        let bad = peers.filter { ($0.level ?? .ok) != .ok }
        return bad.map { "\($0.machine): \($0.summary)" }.joined(separator: "; ")
    }

    func render() {
        let (symbol, color): (String, NSColor?) = {
            if checking { return ("arrow.triangle.2.circlepath", nil) }
            switch overallLevel {
            case .ok: return ("dot.radiowaves.left.and.right", nil)
            case .warning: return ("dot.radiowaves.left.and.right", .systemYellow)
            case .problem: return ("exclamationmark.triangle.fill", .systemRed)
            }
        }()
        if let button = item.button {
            var image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Claude Code Anywhere: \(overallHeadline)")
            if let color, let tinted = image?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color])) {
                image = tinted
                image?.isTemplate = false
            } else {
                image?.isTemplate = true
            }
            button.image = image
            let waiting = state.waitingCount + peers.reduce(0) { $0 + (($1.reachable ? $1.state?.waitingCount : nil) ?? 0) }
            button.imagePosition = .imageLeading
            button.title = image == nil ? (overallLevel == .ok ? "CCA" : "CCA!") : (waiting > 0 ? " \(waiting)" : "")
            button.toolTip = "Claude Code Anywhere: \(overallHeadline)"
        }

        menu.removeAllItems()
        let title = state.machine.isEmpty ? "Claude Code Anywhere" : "Claude Code Anywhere on \(state.machine)"
        addInfo(title, bold: true)
        addInfo(busy ?? (checking ? overallHeadline : state.headline))
        menu.addItem(.separator())
        addInfo(state.orchestratorLine)
        if state.agentUp { addInfo(state.loginLine) }
        for w in state.warnings where !w.contains("Claude Code is not logged in") { addInfo("⚠︎ " + w) }
        menu.addItem(.separator())

        if !state.agentUp {
            if gaveUp {
                addInfo("⚠︎ Restarted \(maxAutoRestarts) times without success; it does not start")
            } else if let since = silentSince, autoRestarts > 0 || Date().timeIntervalSince(since) > 40 {
                addInfo(autoRestarts > 0 ? "Restarted automatically \(autoRestarts)×; waiting for it to answer" : "It will be restarted automatically if it stays silent")
            }
            if !pingOK || gaveUp, let note = riskyInstallNote() { addInfo("⚠︎ " + note) }
            addAction(pingOK ? "Restart the Agent" : "Start the Agent", #selector(restartAgent))
        } else {
            if state.orchestratorLink != nil { addAction("Open the Orchestrator", #selector(openOrchestrator)) }
            addAction(state.loggedIn ? "Sign In to Claude Again…" : "Sign In to Claude…", #selector(signIn))
            if state.needsRemoteControl { addAction("Enable Remote Control…", #selector(enableRemoteControl)) }
            addAction(state.orchestratorUp ? "Restart the Orchestrator" : "Start the Orchestrator", #selector(restartOrchestrator), enabled: state.loggedIn && busy == nil)
            addAction("Restart the Agent", #selector(restartAgent), enabled: busy == nil)
        }
        if state.agentUp {
            menu.addItem(.separator())
            addSessions(state.sessions, heading: "Running on This Mac", to: menu)
            menu.addItem(.separator())
            addInfo("Other Macs", bold: true)
            if checking && (clusterProblem != nil || peers.isEmpty) { addInfo("Looking for your other Macs…") }
            else if let clusterProblem { addInfo("⚠︎ " + clusterProblem) }
            else if peers.isEmpty { addInfo("None found yet on your Tailscale network") }
            for peer in peers { menu.addItem(peerItem(peer)) }
            if !peers.isEmpty { addAction("Update CCA on All Macs", #selector(upgradeAll), enabled: busy == nil) }
        }
        menu.addItem(.separator())
        addAction("Full Disk Access for CCA…", #selector(fullDiskAccess))
        addAction("Open the Logs Folder", #selector(openLogs))
        if !state.versionLine.isEmpty { addInfo(state.versionLine) }
        addAction("Quit the Menu Bar Icon", #selector(quit))
    }

    /// One line per other Mac, with a submenu that holds its details and the actions on it.
    func peerItem(_ peer: Peer) -> NSMenuItem {
        let unsettled = settling && peer.level != .some(.ok) && peer.level != nil
        let color: NSColor = {
            if unsettled { return .systemGray }
            switch peer.level {
            case .some(.ok): return .systemGreen
            case .some(.warning): return .systemYellow
            case .some(.problem): return .systemRed
            case .none: return .systemGray
            }
        }()
        let it = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let title = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: color])
        title.append(NSAttributedString(string: "\(peer.machine): \(unsettled ? "checking…" : peer.summary)"))
        it.attributedTitle = title

        let sub = NSMenu()
        sub.autoenablesItems = false
        if let st = peer.state, peer.reachable {
            addInfo(st.headline, to: sub)
            addInfo(st.orchestratorLine, to: sub)
            addInfo(st.loginLine, to: sub)
            for w in st.warnings where !w.contains("Claude Code is not logged in") { addInfo("⚠︎ " + w, to: sub) }
            if !st.versionLine.isEmpty { addInfo(st.versionLine, to: sub) }
            sub.addItem(.separator())
            addSessions(st.sessions, heading: "Running There", to: sub)
            sub.addItem(.separator())
            if let link = st.orchestratorLink { addAction("Open Its Orchestrator", #selector(openLink(_:)), to: sub, object: link) }
            addAction(st.orchestratorUp ? "Restart Its Orchestrator" : "Start Its Orchestrator", #selector(restartPeerOrchestrator(_:)), enabled: st.loggedIn && busy == nil, to: sub, object: peer.machine)
            addAction(st.loggedIn ? "Sign It In to Claude Again…" : "Sign It In to Claude…", #selector(signInPeer(_:)), enabled: busy == nil, to: sub, object: peer.machine)
            if st.needsRemoteControl { addInfo("Enable Remote Control at that Mac: click its CCA icon", to: sub) }
        } else if peer.online {
            addInfo("Connected to Tailscale, but its CCA agent is not answering", to: sub)
            if let e = peer.error { addInfo(e, to: sub) }
            addInfo("At that Mac: click its CCA icon and choose Start the Agent", to: sub)
        } else {
            addInfo("Not connected to Tailscale: asleep, switched off, or waiting at the login screen", to: sub)
        }
        it.submenu = sub
        return it
    }

    /// The conversations on one Mac, by name. Clicking one opens it in Claude. A marker shows
    /// its state: an orange bubble when it waits on you, dots while it works, a ring when idle.
    func addSessions(_ rows: [SessionRow], heading: String, to target: NSMenu) {
        let waiting = rows.filter { $0.waiting }.count
        addInfo(heading + (waiting > 0 ? " (\(waiting) waiting on you)" : ""), bold: true, to: target)
        if rows.isEmpty { addInfo("Nothing is running", to: target); return }
        for row in rows {
            let it = NSMenuItem(title: row.title, action: #selector(openLink(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = row.link
            it.isEnabled = row.link != nil
            it.toolTip = "\(row.name): \(row.statusText)"
            let (symbol, color): (String, NSColor) = {
                if row.waiting { return ("exclamationmark.bubble.fill", .systemOrange) }
                switch row.status {
                case "busy", "shell": return ("ellipsis.circle.fill", .systemBlue)
                default: return ("circle", .tertiaryLabelColor)
                }
            }()
            if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: row.statusText)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color])) {
                img.isTemplate = false
                it.image = img
            }
            if row.waiting {
                let t = NSMutableAttributedString(string: row.title)
                t.append(NSAttributedString(string: "  waiting on you", attributes: [.foregroundColor: NSColor.systemOrange]))
                it.attributedTitle = t
            }
            target.addItem(it)
        }
    }

    func addInfo(_ text: String, bold: Bool = false, to target: NSMenu? = nil) {
        let limit = 86
        let shown = text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
        let it = NSMenuItem(title: shown, action: nil, keyEquivalent: "")
        it.isEnabled = false
        if text.count > limit { it.toolTip = text }
        if bold { it.attributedTitle = NSAttributedString(string: shown, attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)]) }
        (target ?? menu).addItem(it)
    }

    func addAction(_ title: String, _ action: Selector, enabled: Bool = true, to target: NSMenu? = nil, object: Any? = nil) {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        it.isEnabled = enabled
        it.representedObject = object
        (target ?? menu).addItem(it)
    }

    /// Sign another Mac in from here: that Mac produces the link, this Mac's browser does the
    /// sign-in, and the code that the page shows is sent back to complete it there.
    @objc func signInPeer(_ sender: NSMenuItem) {
        guard let machine = sender.representedObject as? String,
              let path = machine.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return }
        setBusy("Starting a sign-in on \(machine)…")
        agentRequest("POST", "/api/cluster/\(path)/signin/start", timeout: 60) { [weak self] json, code in
            guard let self else { return }
            self.busy = nil
            self.render()
            guard code == 200, let link = json?["url"] as? String, let url = URL(string: link) else {
                notify("Could not start the sign-in on \(machine)", json?["error"] as? String ?? "This Mac's agent did not answer.")
                return
            }
            let account = json?["machineAccount"] as? String ?? "the same account as before"
            NSWorkspace.shared.open(url)

            let alert = NSAlert()
            alert.messageText = "Sign \(machine) in to Claude"
            alert.informativeText = "Your browser has opened Claude's sign-in page. Sign in as \(account). The page then shows a code: paste it here."
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
            field.placeholderString = "Code from the sign-in page"
            alert.accessoryView = field
            alert.addButton(withTitle: "Sign In")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let entered = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entered.isEmpty else { return }

            self.setBusy("Finishing the sign-in on \(machine)…")
            agentRequest("POST", "/api/cluster/\(path)/signin/code", body: ["code": entered], timeout: 170) { [weak self] json, code in
                guard let self else { return }
                self.busy = nil
                if code == 200 {
                    notify("Claude Code Anywhere", "\(machine) is signed in to Claude again. Its Orchestrator returns within a minute.")
                } else {
                    notify("\(machine) was not signed in", json?["error"] as? String ?? "This Mac's agent did not answer.")
                }
                self.refresh()
                self.render()
            }
        }
    }

    @objc func upgradeAll() {
        setBusy("Updating CCA on all Macs…")
        agentRequest("POST", "/api/cluster/upgrade", timeout: 600) { [weak self] json, code in
            guard let self else { return }
            self.busy = nil
            if code == 200 {
                let failed = (json?["peers"] as? [[String: Any]] ?? []).filter { !($0["ok"] as? Bool ?? false) }.compactMap { $0["machine"] as? String }
                notify("Claude Code Anywhere", failed.isEmpty ? "Every Mac was updated. Each agent restarts on its own." : "Updated, except: \(failed.joined(separator: ", ")). Open the menu for details.")
            } else {
                notify("The update did not run", json?["error"] as? String ?? "This Mac's agent did not answer.")
            }
            self.refresh()
            self.render()
        }
    }

    @objc func openLink(_ sender: NSMenuItem) {
        if let link = sender.representedObject as? String, let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }

    @objc func restartPeerOrchestrator(_ sender: NSMenuItem) {
        guard let machine = sender.representedObject as? String,
              let path = machine.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return }
        setBusy("Restarting the Orchestrator on \(machine)…")
        agentRequest("POST", "/api/cluster/\(path)/orchestrator/restart", timeout: 170) { [weak self] json, code in
            guard let self else { return }
            self.busy = nil
            if code == 200 {
                notify("Claude Code Anywhere", "The Orchestrator on \(machine) was restarted. Its conversation is kept.")
            } else {
                notify("The Orchestrator on \(machine) did not restart", json?["error"] as? String ?? "This Mac's agent did not answer.")
            }
            self.refresh()
            self.render()
        }
    }

    func setBusy(_ text: String?) { busy = text; render() }

    @objc func openOrchestrator() {
        if let link = state.orchestratorLink, let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }

    /// macOS asks before a program may read Documents, Desktop or Downloads, and on a Mac with
    /// nobody watching that question is never answered. Full Disk Access for the program that
    /// runs the agent ends those questions. Only a person can grant it, in System Settings; this
    /// opens the right page and puts the program's path on the clipboard.
    @objc func fullDiskAccess() {
        let plist = NSDictionary(contentsOf: agentPlist)
        let program = (plist?["ProgramArguments"] as? [String])?.first ?? "/opt/homebrew/bin/node"
        let real = URL(fileURLWithPath: program).resolvingSymlinksInPath().path
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(real, forType: .string)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }

        let alert = NSAlert()
        alert.messageText = "Give CCA Full Disk Access"
        alert.informativeText = """
        System Settings has opened at Privacy & Security → Full Disk Access.

        1. If "node" is in the list, switch it on.
        2. If it is not: click +, press ⌘⇧G, paste (the path is on the clipboard) and press Return, then switch it on.

        \(real)

        3. Come back here and choose Restart the Agent.

        After Homebrew updates node, the path changes and this has to be done again.
        """
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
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
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(agentPort())/api/cluster?quiet=1")!)
    req.timeoutInterval = 20
    URLSession.shared.dataTask(with: req) { data, _, _ in
        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let s = (json?["selfStatus"] as? [String: Any]).map(State.from) ?? State.agentDown()
        print("level=\(s.level) headline=\(s.headline)")
        print(s.orchestratorLine)
        if s.agentUp { print(s.loginLine) }
        s.warnings.forEach { print("warning: \($0)") }
        s.sessions.forEach { print("session: \($0.title) [\($0.statusText)]\($0.link == nil ? " (no link)" : "")") }
        if let problem = json?["problem"] as? String { print("cluster: \(problem)") }
        for p in (json?["peers"] as? [[String: Any]] ?? []).map(Peer.init) {
            print("peer \(p.machine): level=\(p.level.map { "\($0)" } ?? "none") \(p.summary)")
            p.state?.sessions.forEach { print("  session: \($0.title) [\($0.statusText)]") }
        }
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
