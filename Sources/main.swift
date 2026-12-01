import Cocoa
import QuartzCore

// MARK: - Private Touch Bar API (the same calls Pock / MTMR use to own the Touch Bar globally)

enum PrivateTouchBar {
    private static let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW)

    static func setControlStripPresence(_ id: NSTouchBarItem.Identifier, _ on: Bool) {
        guard let sym = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") else { return }
        typealias F = @convention(c) (CFString, Bool) -> Void
        unsafeBitCast(sym, to: F.self)(id.rawValue as CFString, on)
    }

    static func showCloseBox(_ on: Bool) {
        guard let sym = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") else { return }
        typealias F = @convention(c) (Bool) -> Void
        unsafeBitCast(sym, to: F.self)(on)
    }

    static func addSystemTrayItem(_ item: NSTouchBarItem) {
        let sel = NSSelectorFromString("addSystemTrayItem:")
        guard let m = class_getClassMethod(NSTouchBarItem.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBarItem) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBarItem.self, sel, item)
    }

    static func present(_ bar: NSTouchBar, trayId: NSTouchBarItem.Identifier) {
        let sel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBar, NSString) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBar.self, sel, bar, trayId.rawValue as NSString)
    }

    static func minimize(_ bar: NSTouchBar) {
        let sel = NSSelectorFromString("minimizeSystemModalTouchBar:")
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBar) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBar.self, sel, bar)
    }
}

// MARK: - Status model (reads the files the Claude Code hook writes)

final class StatusModel {
    struct Session { var id: String; var state: String; var since: Double; var workStart: Double; var updated: Double; var tool: String }

    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/claudebar/sessions")
    static let doneHold: Double = 45         // wave the flag this long, then stand still (still tappable)
    static let staleWorking: Double = 20 * 60

    private(set) var mood: Mood = .idle
    private(set) var animStart = CACurrentMediaTime()
    private(set) var sessions: [Session] = []
    private var lastPoll = 0.0
    private var preview: (mood: Mood, until: Double)?
    /// What a menu preview shows on top of the mood (activity, celebration, night...).
    struct PreviewExtras { var activity: Activity? = nil; var celebration: Celebration = .normal
        var night = false; var heavy = false; var workSecs: Double = 30 }
    private var previewExtras = PreviewExtras()
    var onMoodChange: ((Mood) -> Void)?
    /// Sessions on other Macs and open permission requests (see Bridge.swift).
    let bridge = Bridge()
    /// The session you tapped in the queue: it takes the stage while it still needs you.
    var selectedKey: String?
    /// When you tapped it: for a while your pick stays on stage even if another session asks for something.
    var selectedAt = 0.0
    /// "+N" in the queue pages through the Claudes that don't fit.
    var queueOffset = 0
    var ctxCache: [String: (at: Double, value: Int?)] = [:]
    var parentCache: [String: String] = [:]
    var titleCache: [String: (size: UInt64, title: String?)] = [:]
    var bgCache: [String: (size: UInt64, count: Int)] = [:]

    func tick() {
        let now = CACurrentMediaTime()
        guard now - lastPoll >= 0.4 else { return }
        lastPoll = now
        sessions = Self.readSessions()
        // A local session that went on (answered in the Claude app) releases its request on the bar.
        for s in sessions where ["done", "idle", "asking"].contains(s.state) { bridge.sessionMovedOn(s.id, at: s.updated) }
        for s in sessions where s.state == "done" || s.state == "idle" { bridge.clearSubagents(s.id) }
        var m = computeMood()
        if let p = preview {
            if now < p.until { m = p.mood } else { preview = nil }
        }
        setMood(m)
    }

    func startPreview(_ m: Mood, extras: PreviewExtras = PreviewExtras()) {
        previewExtras = extras
        preview = (m, CACurrentMediaTime() + (m == .done ? 20 : (extras.workSecs > 600 ? 26 : 12)))
        mood = m == .idle ? .working : .idle   // force a change so the animation restarts
        lastPoll = 0
        tick()
    }

    private func setMood(_ m: Mood) {
        guard m != mood else { return }
        mood = m
        animStart = CACurrentMediaTime()
        onMoodChange?(m)
    }

    private static func readSessions() -> [Session] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        let now = Date().timeIntervalSince1970
        var out: [Session] = []
        for f in files where !f.hasPrefix(".") {
            let url = dir.appendingPathComponent(f)
            guard let s = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let parts = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 4).map(String.init)
            guard parts.count >= 4, let since = Double(parts[1]), let ws = Double(parts[2]), let up = Double(parts[3]) else { continue }
            if now - up > 12 * 3600 { try? fm.removeItem(at: url); continue }   // abandoned session
            out.append(Session(id: f, state: parts[0], since: since, workStart: ws, updated: up, tool: parts.count > 4 ? parts[4] : ""))
        }
        return out
    }

    var working: [Session] {
        let now = Date().timeIntervalSince1970
        return sessions.filter { $0.state == "working" && now - $0.updated < Self.staleWorking }
    }
    var waiting: [Session] { sessions.filter { $0.state == "waiting" } }
    var done: [Session] {
        let now = Date().timeIntervalSince1970
        return sessions.filter { $0.state == "done" && now - $0.since < Self.doneHold }
    }

    private func computeMood() -> Mood {
        if !waiting.isEmpty || anyoneNeedsYou { return .waiting }
        let now = Date().timeIntervalSince1970
        if !working.isEmpty || bridge.remote.values.contains(where: { $0.state == "working" && now - $0.updated < Self.staleWorking }) {
            return .working
        }
        if !done.isEmpty { return .done }
        return .idle
    }

    // MARK: Details (shown when you tap the mascot)

    let reader = TranscriptReader()
    private var detailCache: (at: Double, sid: String?, details: SessionDetails?, limits: Limits?)?

    /// The session the bar is currently about: the one driving the mood, else the most recent.
    var focusSession: Session? {
        let group: [Session]
        switch mood {
        case .waiting: group = waiting
        case .working: group = working
        case .done: group = done
        case .idle: group = sessions
        }
        return (group.isEmpty ? sessions : group).max { $0.updated < $1.updated }
    }

    func detailInfo() -> (SessionDetails?, Limits?) {
        let now = CACurrentMediaTime()
        let sid = focusSession?.id
        if let c = detailCache, now - c.at < 1, c.sid == sid { return (c.details, c.limits) }
        var d: SessionDetails?
        if let sid {
            let meta = Self.dir.deletingLastPathComponent().appendingPathComponent("meta/\(sid)")
            if let lines = (try? String(contentsOf: meta, encoding: .utf8))?.components(separatedBy: "\n"), lines.count > 1 {
                var info = reader.details(transcript: lines[0]) ?? SessionDetails()
                // Lines 5-6 come from the hook; a session last seen by an older hook only has its folder.
                info.project = lines.count > 5 ? lines[4] : (lines[1] as NSString).lastPathComponent
                info.branch = lines.count > 5 ? lines[5] : ""
                d = info
            }
        }
        var l: Limits?
        if let sid, let d { l = Limits.read(sessionId: sid, details: d) }
        detailCache = (now, sid, d, l)
        return (d, l)
    }

    // MARK: Jump to the session (tap)

    /// Brings the app running the focus session to the front (Terminal, iTerm, VS Code, Claude...).
    func activateFocusApp() {
        if let sid = focusSession?.id { activate(sessionId: sid); return }   // opens that very chat
        if let app = focusApp() {
            app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CommandCatalog.desktopBundleId) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())   // Claude isn't open: start it
        }
    }

    /// Jumps to one session: its own chat in the Claude app, else the app hosting it (Terminal, VS Code...).
    func activate(sessionId sid: String) {
        if let chat = DesktopApp.chat(forCli: sid) { DesktopApp.open(chat); return }
        (Self.hostApp(meta(sid)) ?? focusApp())?.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
    }

    /// Context used by one session, in percent of its window.
    func contextPct(sessionId sid: String) -> Double? {
        let lines = meta(sid)
        guard let path = lines.first, !path.isEmpty, let d = reader.details(transcript: path), d.contextTokens > 0 else { return nil }
        let limit = Limits.read(sessionId: sid, details: d)?.contextLimit
            ?? DesktopApp.defaultContextLimit(model: d.model, tokens: d.contextTokens)
        return 100 * Double(d.contextTokens) / Double(limit)
    }

    /// Every live session for the Sessions page: needs-you first, then working, then the rest, newest first.
    func sessionEntries() -> [SessionEntry] {
        let order = ["waiting": 0, "working": 1, "done": 2]
        let now = Date().timeIntervalSince1970
        return sessions
            .filter { $0.id != "default" && !($0.state == "working" && now - $0.updated > Self.staleWorking) }   // "default": a hook call that had no session id
            .sorted { (order[$0.state] ?? 3, -$0.updated) < (order[$1.state] ?? 3, -$1.updated) }
            .map { s in
                let chat = DesktopApp.chat(forCli: s.id)
                let lines = meta(s.id)
                var title = chat?.title ?? ""
                if title.isEmpty { title = lines.count > 4 ? lines[4] : ((lines.count > 1 ? lines[1] : "") as NSString).lastPathComponent }
                let state = (s.state == "done" && now - s.since > Self.doneHold) ? "idle" : s.state
                return SessionEntry(id: s.id, state: state, title: title, contextPct: contextPct(sessionId: s.id),
                                    desktopLocalId: chat?.localId)
            }
    }

    /// The hook's notes on a session: transcript, cwd, app, ancestor pids, project, branch, project commands.
    func meta(_ sid: String) -> [String] {
        let url = Self.dir.deletingLastPathComponent().appendingPathComponent("meta/\(sid)")
        return (try? String(contentsOf: url, encoding: .utf8))?.components(separatedBy: "\n") ?? []
    }

    /// The GUI app hosting a session: walk up from its first ancestor still alive, else its bundle id.
    /// Brings the app running this session forward (the Claude app if it can't be told).
    func activate(session key: String) -> Bool {
        guard let app = Self.hostApp(meta(key)) else { return false }
        app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        return true
    }

    private static func hostApp(_ lines: [String]) -> NSRunningApplication? {
        let pids = (lines.count > 3 ? lines[3] : "").split(separator: " ").compactMap { pid_t($0) }
        if let live = pids.first(where: { kill($0, 0) == 0 }), let app = guiApp(above: live) { return app }
        if lines.count > 2, !lines[2].isEmpty {
            return NSRunningApplication.runningApplications(withBundleIdentifier: lines[2]).first
        }
        return nil
    }

    func focusApp() -> NSRunningApplication? {
        if let sid = focusSession?.id, let app = Self.hostApp(meta(sid)) { return app }
        // No session info: fall back to the Claude desktop app if it's open.
        return NSRunningApplication.runningApplications(withBundleIdentifier: CommandCatalog.desktopBundleId).first
    }

    /// Where a slash command should go: the app you're in, if it runs a Claude session (its most
    /// recent one), else the app of the session the bar is about.
    func commandTarget() -> (app: NSRunningApplication?, meta: [String]) {
        if let front = NSWorkspace.shared.frontmostApplication {
            for s in sessions.sorted(by: { $0.updated > $1.updated }) {
                let lines = meta(s.id)
                if Self.hostApp(lines)?.processIdentifier == front.processIdentifier { return (front, lines) }
            }
        }
        return (focusApp(), focusSession.map { meta($0.id) } ?? [])
    }

    private var usageCache: (at: Double, usage: AccountUsage?)?
    /// Plan usage from the newest status line snapshot of any session (account-wide).
    func accountUsage() -> AccountUsage? {
        let now = CACurrentMediaTime()
        if let c = usageCache, now - c.at < 2 { return c.usage }
        // Terminal status lines carry it; otherwise read the Claude app's own usage pop-up.
        let u = AccountUsage.fromUsageApp() ?? AccountUsage.latest() ?? AccountUsage.fromApp(ComposerFocus.lastUsage)
        usageCache = (now, u)
        return u
    }

    private static func guiApp(above pid: pid_t) -> NSRunningApplication? {
        var p = pid
        for _ in 0..<20 where p > 1 {
            if let app = NSRunningApplication(processIdentifier: p), app.activationPolicy == .regular { return app }
            p = parentPid(p)
        }
        return nil
    }

    private static func parentPid(_ pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    // MARK: Text for the bar

    func scene() -> Scene {
        let t = CACurrentMediaTime() - animStart
        let now = Date().timeIntervalSince1970
        let isPreview = preview != nil
        let x = previewExtras
        var heavy = isPreview ? x.heavy : false
        if !isPreview, let pct = focusContextPct() { heavy = pct >= 80 }
        switch mood {
        case .idle:
            let night = isPreview ? x.night : Self.isNight()
            var sc = Scene(mood: .idle, t: t, title: night ? "Sleeping" : "Ready",
                           subtitle: night ? "Waiting for your prompt · zzz" : "Waiting for your prompt")
            sc.night = night; sc.heavy = heavy
            return sc
        case .waiting:
            let n = waiting.count
            var sc = Scene(mood: .waiting, t: t, title: "Needs you",
                           subtitle: n > 1 ? "\(n) sessions are asking for permission" : "Claude is asking for permission")
            sc.heavy = heavy
            return sc
        case .working:
            let dots = String(repeating: ".", count: Int(t * 2.5) % 4)
            let w = working.sorted { $0.updated > $1.updated }
            var sub: String
            var activity = Activity.build, workSecs = 0.0
            if let s = w.first, !isPreview {
                activity = Activity.from(tool: s.tool)
                workSecs = now - s.workStart
                sub = "\(Self.label(for: s.tool)) · \(Self.duration(workSecs))"
                if w.count > 1 { sub += " · \(w.count) sessions" }
            } else {
                activity = x.activity ?? .build
                workSecs = x.workSecs + t
                sub = "\(Self.label(for: Self.sampleTool(activity))) · \(Self.duration(t))"
            }
            if heavy { sub = "Context nearly full · " + sub }
            // A new spinner verb every few seconds, starting somewhere different each prompt.
            let seed = Int(working.first?.workStart ?? 0) % SpinnerVerbs.all.count
            let verb = SpinnerVerbs.all[(seed + Int(t / 3.2) * 11) % SpinnerVerbs.all.count]  // 11 is coprime with the count, so every verb comes up
            var sc = Scene(mood: .working, t: t, title: verb + dots, subtitle: sub)
            sc.activity = activity; sc.workSecs = workSecs; sc.heavy = heavy
            return sc
        case .done:
            var sub = "All finished"
            var cel = isPreview ? x.celebration : .normal
            if let s = done.max(by: { $0.since < $1.since }), !isPreview, s.workStart > 0, s.since > s.workStart {
                sub = "Finished in \(Self.duration(s.since - s.workStart))"
                cel = celebration(sessionId: s.id, since: s.workStart)
            }
            switch cel {
            case .push: sub = "Pushed · " + sub
            case .commit: sub = "Committed · " + sub
            case .tests: sub = "Tests passed · " + sub
            case .normal: break
            }
            var sc = Scene(mood: .done, t: t, title: "Done!", subtitle: sub)
            sc.celebration = cel
            return sc
        }
    }

    static func sampleTool(_ a: Activity) -> String {
        switch a {
        case .build: return "mcp__x"; case .read: return "Read"; case .write: return "Edit"
        case .command: return "Bash"; case .web: return "WebFetch"; case .search: return "Grep"
        case .agent: return "Agent"; case .think: return ""
        }
    }

    /// 11 pm to 6 am (switch off with `defaults write com.touchbarclaude.app nightMode -bool NO`).
    static func isNight() -> Bool {
        guard UserDefaults.standard.object(forKey: "nightMode") as? Bool ?? true else { return false }
        let h = Calendar.current.component(.hour, from: Date())
        return h >= 23 || h < 6
    }

    /// Context of the session the bar is about, in percent.
    func focusContextPct() -> Double? {
        let (d, l) = detailInfo()
        guard let d, d.contextTokens > 0, let lim = l?.contextLimit, lim > 0 else { return nil }
        return 100 * Double(d.contextTokens) / Double(lim)
    }

    /// The session asking for permission (the newest one, if several).
    var waitingSessionId: String? { waiting.max { $0.updated < $1.updated }?.id }

    /// A few characters for small spaces (the island's right side): time at work, "!" or "✓".
    func shortStatus() -> (String, NSColor) {
        switch mood {
        case .idle: return ("", .clear)
        case .waiting: return ("!", NSColor(srgbRed: 1, green: 0.62, blue: 0.2, alpha: 1))
        case .done: return ("✓", NSColor(srgbRed: 0.45, green: 0.85, blue: 0.5, alpha: 1))
        case .working:
            let secs: Double
            if preview == nil, let s = working.max(by: { $0.updated < $1.updated }) {
                secs = Date().timeIntervalSince1970 - s.workStart
            } else {
                secs = CACurrentMediaTime() - animStart
            }
            let s = Int(max(0, secs))
            return (s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h", NSColor(white: 1, alpha: 0.8))
        }
    }

    /// The app that hosts a session (the Claude app for its chats).
    func hostApp(sessionId sid: String) -> NSRunningApplication? {
        if DesktopApp.chat(forCli: sid) != nil {
            return NSRunningApplication.runningApplications(withBundleIdentifier: CommandCatalog.desktopBundleId).first
        }
        return Self.hostApp(meta(sid)) ?? focusApp()
    }

    private var celebrationCache: [String: (at: Double, kind: Celebration)] = [:]
    /// What a finished turn achieved, from the events the hook logged (git push, commit, passing tests).
    func celebration(sessionId sid: String, since: Double) -> Celebration {
        let now = CACurrentMediaTime()
        if let c = celebrationCache[sid], now - c.at < 2 { return c.kind }
        let url = Self.dir.deletingLastPathComponent().appendingPathComponent("events/\(sid)")
        var best = Celebration.normal
        let rank: [Celebration: Int] = [.normal: 0, .tests: 1, .commit: 2, .push: 3]
        for line in ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 2, let ts = Double(parts[1]), ts >= since - 1 else { continue }
            let k: Celebration = parts[0] == "push" ? .push : parts[0] == "commit" ? .commit : parts[0] == "tests" ? .tests : .normal
            if rank[k]! > rank[best]! { best = k }
        }
        celebrationCache[sid] = (now, best)
        return best
    }

    static func label(for tool: String) -> String {
        switch tool {
        case "": return "Thinking"
        case "Bash", "BashOutput", "KillShell": return "Running a command"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "Editing files"
        case "Read": return "Reading files"
        case "Grep", "Glob", "LS": return "Searching the code"
        case "WebFetch", "WebSearch": return "Browsing the web"
        case "Task", "Agent": return "Running a subagent"
        case "TodoWrite": return "Planning"
        default: return tool.hasPrefix("mcp__") ? "Using a tool" : tool
        }
    }

    static func duration(_ s: Double) -> String {
        let s = Int(max(0, s))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }
}

// MARK: - Spinner verbs (the playful words Claude Code shows while it works)

enum SpinnerVerbs {
    // Only words of similar width (about 65-86 pt at the title font), so the subtitle column
    // stays tight: no gap left by one very long word, no tiny ones that look lost.
    static let all = [
        "Forging", "Herding", "Stewing", "Brewing", "Ideating", "Crafting", "Honking",
        "Hustling", "Whirring", "Thinking", "Clauding", "Doodling", "Noodling", "Hatching",
        "Finagling", "Churning", "Shucking", "Puttering", "Tinkering", "Moseying", "Conjuring",
        "Mustering", "Wrangling", "Pondering", "Crunching", "Cogitating", "Marinating", "Simmering",
    ]
}

// MARK: - Views

final class MascotView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }   // clickable in the island
    let model: StatusModel
    let compact: Bool
    var onTap: (() -> Void)?
    /// Full bar: where the tap landed, with the session drawn there ("" = the status text).
    var onTapAt: ((String?) -> Void)?
    private(set) var hits: [(CGRect, String)] = []
    var onLongPress: (() -> Void)?
    private var swallowTap = false
    /// Full bar only: show model / context / usage instead of the status text.
    var detailsUntil: Double = 0
    var showingDetails: Bool { !compact && CACurrentMediaTime() < detailsUntil }
    func toggleDetails() { detailsUntil = showingDetails ? 0 : CACurrentMediaTime() + 15 }

    init(model: StatusModel, compact: Bool) {
        self.model = model
        self.compact = compact
        super.init(frame: NSRect(x: 0, y: 0, width: compact ? 46 : MascotView.fullWidth, height: 30))
        wantsLayer = true
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.allowedTouchTypes = .direct
        addGestureRecognizer(tap)
        let hold = NSPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.allowedTouchTypes = .direct
        hold.minimumPressDuration = 0.45
        addGestureRecognizer(hold)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Room for the page + the page switcher (112). The 15"/16" Touch Bar has 660 pt for apps; the 13" one
    /// (2008 px, not 2170) about 81 pt less, and the switcher buttons would be dropped if the page didn't shrink.
    /// Override with `defaults write com.touchbarclaude.app pageWidth -float <pt>`.
    static let fullWidth: CGFloat = {
        if let w = UserDefaults.standard.object(forKey: "pageWidth") as? Double, w >= 300 { return CGFloat(w) }
        return smallTouchBar ? 696 : 781   // the whole bar up to the mic key and page switcher at the far right
    }()

    /// 13-inch MacBook Pros with a Touch Bar (2016-2022).
    static var smallTouchBar: Bool {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        let model = String(cString: buf)
        return ["MacBookPro13,2", "MacBookPro13,1", "MacBookPro14,2", "MacBookPro15,2", "MacBookPro15,4",
                "MacBookPro16,2", "MacBookPro16,3", "MacBookPro17,1", "Mac14,7"].contains(model)
    }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: compact ? 46 : Self.fullWidth, height: 30) }

    @objc private func tapped(_ g: NSClickGestureRecognizer) {
        if swallowTap { swallowTap = false; return }   // the finger-up that ended a long press
        if let onTapAt {
            let p = g.location(in: self)
            onTapAt(hits.last { $0.0.contains(p) }?.1)
        } else {
            onTap?()
        }
    }

    @objc private func held(_ g: NSPressGestureRecognizer) {
        guard g.state == .began else { return }
        swallowTap = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.swallowTap = false }
        onLongPress?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        if model.mood == .waiting {
            // Pulse the background orange so it's seen from the corner of the eye.
            let t = model.scene().t
            let k = 0.5 + 0.5 * sin(t * 2 * .pi / 1.2)
            let a = t < 10 ? 0.12 + 0.2 * k : 0.06 + 0.08 * k
            c.setFillColor(CGColor(srgbRed: 1, green: 0.55, blue: 0.15, alpha: CGFloat(a)))
            c.fill(bounds)
        }
        if showingDetails {
            Renderer.draw(c, bounds: NSRect(x: 0, y: 0, width: 46, height: bounds.height), scene: model.scene(), compact: true)
            let (d, l) = model.detailInfo()
            DetailsRenderer.draw(c, bounds: bounds, details: d, limits: l)
        } else if compact {
            Renderer.draw(c, bounds: bounds, scene: model.scene(), compact: true)
        } else {
            drawStage(c)
        }
    }

    /// Bühne: who needs you stands big with a bubble, everyone else queues small on the right.
    private func drawStage(_ c: CGContext) {
        let acts = model.actors
        let t = CACurrentMediaTime() - model.animStart
        var h: [(CGRect, String)] = []
        // The queue follows right after the bubble / status text, so it stays near what you look at.
        let maxQ = bounds.width * 0.45
        guard let focus = StageRenderer.focus(acts, selected: model.selectedKey, selectedAt: model.selectedAt) else {
            Renderer.draw(c, bounds: bounds, scene: model.scene(), compact: false)
            hits = [(bounds, "")]
            return
        }
        let others = StageRenderer.queueOrder(acts.filter { $0.key != focus.key })
        if focus.needsYou || StageRenderer.askFresh(focus, selected: model.selectedKey, selectedAt: model.selectedAt) {
            let qw = StageRenderer.queueWidth(others, maxW: maxQ, offset: model.queueOffset)
            let r = NSRect(x: 0, y: 0, width: bounds.width - qw - (qw > 0 ? 12 : 0), height: bounds.height)
            let end = StageRenderer.drawFocus(c, bounds: r, focus: focus, text: StageRenderer.bubbleText(focus), t: t)
            h.append((NSRect(x: 0, y: 0, width: end, height: bounds.height), focus.key))
            StageRenderer.drawQueue(c, x0: end + 12, maxW: maxQ, height: bounds.height, others: others, t: t, offset: model.queueOffset, ctx: { [model] in model.context($0) }, hits: &h)
        } else {
            // Whoever you picked (or the busiest one): its project, what it does, for how long, context.
            let scene = StageRenderer.statusScene(focus, model: model, t: t)
            let textW = StageRenderer.statusWidth(scene) + 90 + CGFloat(min(focus.helpers, 4)) * 14
            let textEnd: CGFloat = others.isEmpty ? bounds.width
                : min(bounds.width - StageRenderer.queueWidth(others, maxW: maxQ, offset: model.queueOffset) - 12, max(textW, 200))
            let r = NSRect(x: 0, y: 0, width: textEnd, height: bounds.height)
            StageRenderer.style(focus)
            Renderer.textOffset = focus.helpers > 0 ? CGFloat(min(focus.helpers, 4)) * 14 + 4 : 0
            Renderer.draw(c, bounds: r, scene: scene, compact: false)
            Renderer.textOffset = 0
            StageRenderer.unstyle()
            StageRenderer.drawMinis(c, focus, x: 46, y: 18, t: t)
            h.append((r, focus.key))
            StageRenderer.drawQueue(c, x0: textEnd + 12, maxW: maxQ, height: bounds.height, others: others, t: t, offset: model.queueOffset, ctx: { [model] in model.context($0) }, hits: &h)
        }
        // Something is broken (Tailscale off, port busy, no permission): a small warning, tap for details.
        let problems = (NSApp.delegate as? AppDelegate)?.problems ?? []
        if !problems.isEmpty, let warn = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Problem") {
            let r = NSRect(x: bounds.maxX - 18, y: 7, width: 16, height: 16)
            NSColor.systemYellow.set()
            warn.withSymbolConfiguration(.init(paletteColors: [.black, .systemYellow]))?.draw(in: r)
            h.append((r.insetBy(dx: -4, dy: -7), "+problems"))
        }
        hits = h
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSTouchBarDelegate, NSMenuDelegate {
    let model = StatusModel()
    let trayId = NSTouchBarItem.Identifier("com.touchbarclaude.tray")
    let mainId = NSTouchBarItem.Identifier("com.touchbarclaude.main")
    let navId = NSTouchBarItem.Identifier("com.touchbarclaude.nav")
    let micId = NSTouchBarItem.Identifier("com.touchbarclaude.mic")
    let newId = NSTouchBarItem.Identifier("com.touchbarclaude.new")
    lazy var newButton: NSButton = {
        let b = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: "Neue Session") ?? NSImage(),
                         target: self, action: #selector(newSession))
        b.widthAnchor.constraint(equalToConstant: 36).isActive = true
        return b
    }()
    let micButton = NSButton(image: Dictation.micImage(on: false) ?? NSImage(), target: nil, action: nil)
    private var dictating = false
    private var dictationGen = 0
    var bar: NSTouchBar!
    var trayView: MascotView!
    var fullView: MascotView!
    var statusItem: NSStatusItem!

    // Pages: the mascot (status), "/" (slash commands) and stats, switched from the right of the bar.
    enum Page: Int { case status, sessions, commands, stats }
    private(set) var page: Page = .status
    let pageHost = NSView()
    let commandsPage = CommandsPage(frame: .zero)
    let approvalView = ApprovalView(frame: .zero)
    let replyView = QuickReplyView(frame: .zero)
    let today = TodayStats()
    var statsView: StatsView!
    var nav: NSSegmentedControl!
    static let navWidth: CGFloat = 128
    let sessionsPage = SessionsPage(frame: .zero)

    /// Press Return after typing a command (off: it's typed and you press Return yourself).
    var runCommands: Bool {
        get { UserDefaults.standard.object(forKey: "runCommands") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "runCommands") }
    }
    var timer: Timer?
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    /// Bring the bar back on every status change, Ready included. Closing it with ✕ (or Hide)
    /// still works: it stays closed until Claude's status next changes.
    var keepShowing: Bool {
        get { UserDefaults.standard.object(forKey: "keepShowing") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepShowing") }
    }
    let keepItem = NSMenuItem(title: "Keep on Touch Bar", action: nil, keyEquivalent: "")
    /// While any screenshot UI is on screen (⌘⇧3 thumbnail, ⌘⇧4 crosshair, ⌘⇧5 toolbar, ⌘⇧6),
    /// the bar steps aside so the Touch Bar shows the screenshot controls (Cancel, Options...).
    private var steppedAside = false
    private var lastScreenshotCheck = 0.0
    private static let screenshotApps: Set<String> = ["com.apple.screencaptureui", "com.apple.screencapture", "com.apple.Screenshot"]

    /// Checks window owners only (no window titles or contents, so no Screen Recording permission).
    private static func screenshotOnScreen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { w in
            let name = (w[kCGWindowOwnerName as String] as? String ?? "").lowercased()
            if name.contains("screencapture") || name == "screenshot" { return true }
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t else { return false }
            return screenshotApps.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
        }
    }

    private func checkScreenshot() {
        let now = CACurrentMediaTime()
        guard now - lastScreenshotCheck > 0.4 else { return }
        lastScreenshotCheck = now
        let on = Self.screenshotOnScreen()
        if on, !steppedAside {
            steppedAside = true
            PrivateTouchBar.minimize(bar)
        } else if !on, steppedAside {
            steppedAside = false
            if keepShowing { showBar() }
        }
    }

    var autoShow: Bool {
        get { UserDefaults.standard.object(forKey: "autoShow") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoShow") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        // Only one Touchbar Claude: a second copy (started by hand next to the login one) would own the
        // bar but not the network port, and remote sessions would vanish. The newest one wins.
        for other in NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            where other.processIdentifier != getpid() { other.forceTerminate() }
        let titleFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
        Renderer.workingTitleWidth = SpinnerVerbs.all
            .map { NSAttributedString(string: $0 + "...", attributes: [.font: titleFont]).size().width }
            .max() ?? 82
        fullView = MascotView(model: model, compact: false)
        fullView.widthAnchor.constraint(equalToConstant: MascotView.fullWidth).isActive = true
        trayView = MascotView(model: model, compact: true)
        trayView.widthAnchor.constraint(equalToConstant: 46).isActive = true
        // Tap: jump to the app running Claude. Long-press: model / context / usage details.
        trayView.onTap = { [weak self] in self?.showBar() }
        trayView.onLongPress = { [weak self] in
            self?.showBar()
            self?.setPage(.status)
            self?.fullView.detailsUntil = CACurrentMediaTime() + 15
        }
        fullView.onTapAt = { [weak self] key in self?.stageTapped(key) }
        fullView.onLongPress = { [weak self] in self?.fullView.toggleDetails() }
        setupPages()

        if useScreenTop {
            // No Touch Bar (or you'd rather see it on screen): the same pages live in the island instead.
            island = Island(model: model, pageHost: pageHost, nav: nav, pageWidth: MascotView.fullWidth, navWidth: Self.navWidth)
        } else {
            bar = NSTouchBar()
            bar.delegate = self
            bar.defaultItemIdentifiers = [mainId, newId, navId, micId]   // mic at the far right

            let tray = NSCustomTouchBarItem(identifier: trayId)
            tray.view = trayView
            PrivateTouchBar.addSystemTrayItem(tray)
            PrivateTouchBar.setControlStripPresence(trayId, true)
            PrivateTouchBar.showCloseBox(false)   // no ✕: hide the bar from the menu bar icon instead
        }

        setupMenuBar()

        model.onMoodChange = { [weak self] m in
            guard let self, !self.steppedAside else { return }
            if self.keepShowing || (self.autoShow && m != .idle) { self.showBar() }
            if m == .waiting { self.setPage(.status) }   // Claude needs you: show that, whatever page is up
            self.island?.moodChanged(m)
        }
        model.bridge.onChange = { [weak self] in
            guard let self, !self.asleep, !self.steppedAside else { return }
            if self.model.anyoneNeedsYou { self.showBar(); if self.page == .commands { self.setPage(.status) } }
        }
        model.bridge.start()
        _ = BuiltinScan.names()   // warm up the built-in command list in the background
        model.tick()
        if onlyWithClaude && !ClaudePresence.isRunning() {
            sleep()   // started at login with no Claude around: stay out of sight until one starts
        } else {
            startAnimating()
            showBar()
        }
        watchForClaude()
    }

    // MARK: Only while Claude is running

    /// Show the bar, the Control Strip mascot and the menu bar icon only while the Claude app or
    /// Claude Code in a terminal is running. Otherwise everything is hidden and the animation stops.
    var onlyWithClaude: Bool {
        get { UserDefaults.standard.object(forKey: "onlyWithClaude") as? Bool ?? false }   // off: a Claude always waits, a tap opens the app
        set { UserDefaults.standard.set(newValue, forKey: "onlyWithClaude") }
    }
    private(set) var asleep = false
    private var goneSince: Double?
    private var presenceTimer: Timer?

    private func watchForClaude() {
        // The Claude app opening or quitting is announced; Claude Code in a terminal is checked every 2 s.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == CommandCatalog.desktopBundleId { self?.checkForClaude() }
            }
        }
        presenceTimer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.checkForClaude() }
        RunLoop.main.add(presenceTimer!, forMode: .common)
    }

    private func checkForClaude() {
        if !onlyWithClaude || ClaudePresence.isRunning() {
            goneSince = nil
            if asleep { wake() }
        } else if !asleep {
            // Wait a moment first, so quitting and restarting Claude doesn't make the bar flicker.
            let now = CACurrentMediaTime()
            if let since = goneSince, now - since >= 3 { sleep() } else if goneSince == nil { goneSince = now }
        }
    }

    private func sleep() {
        asleep = true
        goneSince = nil
        if let island {
            island.hide()
        } else {
            PrivateTouchBar.minimize(bar)
            PrivateTouchBar.setControlStripPresence(trayId, false)
        }
        statusItem.isVisible = false
        timer?.invalidate()
        timer = nil
        setPage(.status)
    }

    private func wake() {
        asleep = false
        if island == nil { PrivateTouchBar.setControlStripPresence(trayId, true) }
        statusItem.isVisible = true
        model.tick()
        startAnimating()
        showBar()
    }

    private func startAnimating() {
        guard timer == nil else { return }
        timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.frame() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    @objc private func toggleOnlyWithClaude(_ sender: NSMenuItem) {
        onlyWithClaude.toggle()
        sender.state = onlyWithClaude ? .on : .off
        checkForClaude()
    }

    private var ringUpdated = 0.0
    private var lastSoundCheck = 0.0
    private var ringValue: Int?

    /// The stats key is a ring that fills with the 5-hour limit (like the Claude Usage app); tap it for details.
    private func updateUsageRing() {
        let u = model.accountUsage()
        let pct = u?.fiveHour.map { Int($0.rounded()) }
        guard pct != ringValue || nav.image(forSegment: 3) == nil else { return }
        ringValue = pct
        nav.setImage(Self.ringImage(pct), forSegment: 3)
    }

    static func ringImage(_ pct: Int?) -> NSImage {
        NSImage(size: NSSize(width: 24, height: 24), flipped: false) { r in
            let c = NSPoint(x: r.midX, y: r.midY), radius: CGFloat = 10.5
            let track = NSBezierPath()
            track.appendArc(withCenter: c, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = 3
            NSColor(white: 1, alpha: pct == nil ? 0.12 : 0.25).setStroke()
            track.stroke()
            // Black and white like the Claude Usage menu bar ring: just how full it is, no number.
            if let p = pct, p > 0 {
                let arc = NSBezierPath()   // clockwise from 12 o'clock
                arc.appendArc(withCenter: c, radius: radius, startAngle: 90, endAngle: 90 - 360 * CGFloat(min(p, 100)) / 100, clockwise: true)
                arc.lineWidth = 3
                arc.lineCapStyle = .round
                NSColor.white.setStroke()
                arc.stroke()
            }
            return true
        }
    }

    // MARK: Live command suggestions

    /// Everything for this session; `typedQuery` narrows what the "/" page shows.
    private var allCommands: [SlashCommand] = []
    private var typedQuery: String?
    private var autoOpenedCommands = false
    private var lastTypedCheck = 0.0

    /// Typing "/ad" in Claude's input jumps the bar to the matching commands; tap one to complete it.
    private func checkTyping() {
        let now = CACurrentMediaTime()
        guard now - lastTypedCheck > 0.3, !asleep, AXIsProcessTrusted() else { return }
        lastTypedCheck = now
        var q: String?
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == CommandCatalog.desktopBundleId,
           let t = ComposerFocus.typedText(pid: front.processIdentifier) {
            // The word you are typing at the end of the message (skills work mid-message too): "/ad" -> "ad".
            let last = t.split(omittingEmptySubsequences: false, whereSeparator: { $0 == " " || $0 == "\n" }).last.map(String.init) ?? ""
            if last.hasPrefix("/"), last.count < 60, !last.dropFirst().contains("/") { q = String(last.dropFirst()) }
        }
        guard q != typedQuery else { return }
        typedQuery = q
        if q != nil {
            if page != .commands { autoOpenedCommands = true; setPage(.commands) } else { applyFilter() }
            showBar()
        } else {
            if autoOpenedCommands, page == .commands { setPage(.status) } else { applyFilter() }
            autoOpenedCommands = false
        }
    }

    private func applyFilter() {
        guard let q = typedQuery?.lowercased(), !q.isEmpty else { return commandsPage.setCommands(allCommands) }
        func short(_ c: SlashCommand) -> String { c.name.split(separator: ":").last.map(String.init)?.lowercased() ?? c.name }
        let starts = allCommands.filter { $0.name.lowercased().hasPrefix(q) || short($0).hasPrefix(q) }
        let contains = allCommands.filter { c in !starts.contains(c) && c.name.lowercased().contains(q) }
        commandsPage.setCommands(starts + contains)
    }

    private func frame() {
        model.tick()
        checkTyping()
        let now = CACurrentMediaTime()
        if now - lastSoundCheck > 0.5 { lastSoundCheck = now; checkSounds(); if StatusModel.demo { demoControls() } }
        if now - ringUpdated > 20 { ringUpdated = now; updateUsageRing() }
        if let island { island.tick() } else { checkScreenshot() }
        if !replyView.isHidden {
            if replyView.expired || !(model.actors.contains { $0.key == replyView.actor?.key && $0.asking }) { closeReply() }
            else { replyView.needsDisplay = true }
        }
        if !approvalView.isHidden {
            if let q = approvalView.request, !model.bridge.requests.contains(where: { $0 === q }) || approvalView.expired {
                closeApproval()
            } else {
                approvalView.needsDisplay = true
            }
        }
        switch page {
        case .status: fullView.needsDisplay = true
        case .stats:
            today.refresh(ifOlderThan: 15)
            statsView.needsDisplay = true
        case .commands: break
        case .sessions:
            let now = CACurrentMediaTime()
            if now - lastSessionsRefresh > 1 { lastSessionsRefresh = now; sessionsPage.setEntries(model.sessionEntries()) }
        }
        trayView.needsDisplay = true
    }

    // MARK: Pages

    private var lastSessionsRefresh = 0.0

    private func setupPages() {
        statsView = StatsView(model: model, today: today)
        commandsPage.onPick = { [weak self] cmd in self?.send(cmd) }
        sessionsPage.onPick = { [weak self] e in self?.model.activate(sessionId: e.id) }
        pageHost.translatesAutoresizingMaskIntoConstraints = false
        pageHost.widthAnchor.constraint(equalToConstant: MascotView.fullWidth).isActive = true
        pageHost.heightAnchor.constraint(equalToConstant: 30).isActive = true
        approvalView.isHidden = true
        approvalView.onDecide = { [weak self] q, allow in
            guard let self else { return }
            self.model.bridge.decide(q, allow: allow)
            // Next open request: same session first, then whoever has been waiting longest.
            let acts = self.model.actors
            if let a = acts.first(where: { $0.key == q.session && !$0.pending.isEmpty }) ?? acts.first(where: { !$0.pending.isEmpty }),
               let next = a.pending.first {
                self.model.selectedKey = a.key
                self.approvalView.actor = a
                self.approvalView.request = next
            } else {
                self.closeApproval()
            }
        }
        approvalView.onInApp = { [weak self] in self?.closeApproval(); self?.openClaude() }
        approvalView.onClose = { [weak self] in self?.closeApproval() }
        replyView.isHidden = true
        replyView.onClose = { [weak self] in self?.closeReply() }
        replyView.onReply = { [weak self] a, text in self?.closeReply(); self?.reply(a, text) }
        for v in [fullView!, sessionsPage, commandsPage, statsView!, approvalView, replyView] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            pageHost.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: pageHost.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: pageHost.trailingAnchor),
                v.topAnchor.constraint(equalTo: pageHost.topAnchor),
                v.bottomAnchor.constraint(equalTo: pageHost.bottomAnchor),
            ])
        }

        nav = FirstClickSegmentedControl(labels: ["", "", "", ""], trackingMode: .selectOne, target: self, action: #selector(navChanged(_:)))
        // Native-looking SF Symbols; the stats key is the usage ring (see updateUsageRing).
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        nav.setImage(Self.menuIcon(), forSegment: 0)
        for (i, name, alt) in [(1, "rectangle.stack", "Sessions"), (2, "terminal", "Befehle")] {
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: alt)?.withSymbolConfiguration(cfg) {
                nav.setImage(img, forSegment: i)
            } else {
                nav.setLabel(alt, forSegment: i)
            }
        }
        updateUsageRing()
        for i in 0..<4 { nav.setWidth((Self.navWidth - 10) / 4, forSegment: i) }
        nav.widthAnchor.constraint(equalToConstant: Self.navWidth).isActive = true
        setPage(.status)
    }

    // MARK: Stage taps and approvals

    private func stageTapped(_ key: String?) {
        if key == "+more" { model.queueOffset += 1; return }
        if key == "+problems" { statusItem.button?.performClick(nil); return }   // details in the menu
        guard let key, !key.isEmpty, let a = model.actors.first(where: { $0.key == key }) else {
            model.activateFocusApp()
            return
        }
        let onStage = StageRenderer.focus(model.actors, selected: model.selectedKey, selectedAt: model.selectedAt)?.key == a.key
        if a.asking, !StageRenderer.askFresh(a, selected: model.selectedKey, selectedAt: model.selectedAt) {
            model.selectedKey = a.key      // a quiet question: tap shows its bubble again, next tap opens Claude
            model.selectedAt = CACurrentMediaTime()
            return
        }
        if !onStage {
            model.selectedKey = a.key      // tapped in the queue: it takes the stage
            model.selectedAt = CACurrentMediaTime()
        } else if !a.pending.isEmpty {
            approvalView.actor = a
            approvalView.request = a.pending.first
            approvalView.isHidden = false
            fullView.isHidden = true
        } else if a.asking {
            replyView.actor = a            // answer the question right here (or open it)
            replyView.isHidden = false
            fullView.isHidden = true
        } else if let chat = DesktopApp.chat(forCli: a.key) {
            DesktopApp.open(chat)          // straight into that very chat (claude://code/continue)
        } else if a.remote || !model.activate(session: a.key) {
            openClaude()                   // Remote Control sessions are answered in this Mac's Claude app
        }
    }

    /// Screenshot mode only: `defaults write com.touchbarclaude.app demoPage -int 0|1|2|3` switches the page,
    /// `demoOpen -bool YES` opens the first open request as if it had been tapped (see docs/demo.sh).
    private func demoControls() {
        let d = UserDefaults.standard
        if let p = d.object(forKey: "demoPage") as? Int, let page = Page(rawValue: p), page != self.page { setPage(page) }
        if d.bool(forKey: "demoOpen"), approvalView.isHidden,
           let a = model.actors.first(where: { !$0.pending.isEmpty }) {
            approvalView.actor = a
            approvalView.request = a.pending.first
            approvalView.isHidden = false
            fullView.isHidden = true
        } else if !d.bool(forKey: "demoOpen"), !approvalView.isHidden { closeApproval() }
        if d.bool(forKey: "demoReply"), replyView.isHidden, let a = model.actors.first(where: { $0.asking }) {
            replyView.actor = a; replyView.isHidden = false; fullView.isHidden = true
        }
        if d.bool(forKey: "demoMic") != dictating { setDictating(d.bool(forKey: "demoMic")) }
    }

    private func closeReply() {
        replyView.isHidden = true
        fullView.isHidden = page != .status || !approvalView.isHidden
    }

    /// Opens the session's chat and, with `text`, types it as your answer (Return included).
    private func reply(_ a: Actor, _ text: String?) {
        guard let chat = DesktopApp.chat(forCli: a.key), !a.remote else { openClaude(); return }
        DesktopApp.open(chat)
        guard let text else { return }
        guard KeyTyper.allowed else { KeyTyper.requestAccess(); return }
        // Wait until the Claude app is in front and has switched to that chat, then type into its input.
        func attempt(_ n: Int) {
            if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == CommandCatalog.desktopBundleId {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    ComposerFocus.focus(pid: front.processIdentifier)
                    KeyTyper.type(text, pressReturn: true) {}
                }
            } else if n < 60 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { attempt(n + 1) }
            }
        }
        attempt(0)
    }

    private func closeApproval() {
        approvalView.isHidden = true
        approvalView.request = nil
        fullView.isHidden = page != .status
    }

    // MARK: Dictation (mic key)

    /// Claude app forward (started if needed), then its voice shortcut. Tap again: the same shortcut stops it.
    @objc private func toggleDictation() {
        ComposerFocus.note("mic tapped: post events \(KeyTyper.allowed), accessibility \(AXIsProcessTrusted())")
        guard KeyTyper.allowed else {
            KeyTyper.requestAccess()
            return
        }
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: CommandCatalog.desktopBundleId).isEmpty
        openClaude()
        func attempt(_ n: Int) {
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == CommandCatalog.desktopBundleId
            if front {
                DispatchQueue.main.asyncAfter(deadline: .now() + (wasRunning ? 0.15 : 1.5)) { [weak self] in
                    let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
                    if let mic = ComposerFocus.micButton(pid: pid) {
                        // Same as clicking Claude's mic: keeps dictating when you switch apps.
                        let was = ComposerFocus.isDictating(mic)
                        AXUIElementPerformAction(mic, kAXPressAction as CFString)
                        self?.setDictating(!was)
                        if !was { self?.watchDictation(pid: pid) }
                        return
                    } else {
                        // Fallback: ⌘D, which only reaches the chat while its input has the cursor.
                        if !(self?.dictating ?? false) { ComposerFocus.focus(pid: pid) }
                        Thread.sleep(forTimeInterval: 0.15)
                        Dictation.pressShortcut()
                    }
                    self?.setDictating(!(self?.dictating ?? false))
                }
            } else if n < 100 {   // up to ~10 s while the app starts
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { attempt(n + 1) }
            }
        }
        attempt(0)
    }

    /// Follows Claude's own mic: the key turns red while it records and back when it stops,
    /// whoever started or stopped it (the bar, a click in the app, or Claude itself).
    private var dictationTimer: Timer?
    private func watchDictation(pid: pid_t) {
        dictationTimer?.invalidate()
        var misses = 0, ticks = 0
        dictationTimer = Timer(timeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            ticks += 1
            guard ticks > 1 else { return }   // give Claude a moment to switch its mic on
            if let mic = ComposerFocus.micButton(pid: pid, quiet: true) {
                misses = 0
                if !ComposerFocus.isDictating(mic) { self.setDictating(false) }
            } else {
                misses += 1
                if misses > 5 { self.setDictating(false) }
            }
            if !self.dictating { t.invalidate() }
        }
        RunLoop.main.add(dictationTimer!, forMode: .common)
    }

    private func setDictating(_ on: Bool) {
        dictating = on
        micButton.image = Dictation.micImage(on: on)
        micButton.bezelColor = on ? NSColor.systemBlue : nil   // like Claude's own mic while it records
        dictationGen += 1
        let gen = dictationGen
        // We can't see when Claude stops listening by itself: reset the key after 2 minutes.
        if on { DispatchQueue.main.asyncAfter(deadline: .now() + 900) { [weak self] in if self?.dictationGen == gen { self?.setDictating(false) } } }   // safety net
    }

    /// "+": a new Claude Code session in the Claude app (it asks which folder).
    @objc private func newSession() {
        if let url = URL(string: "claude://code/new") { NSWorkspace.shared.open(url) }
    }

    // MARK: Sounds

    /// A short system sound when a session finishes or starts waiting for you (menu bar: "Töne").
    var soundsOn: Bool {
        get { UserDefaults.standard.object(forKey: "sounds") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "sounds") }
    }
    private var lastStates: [String: (needs: Bool, state: String, workStart: Double)] = [:]
    private var lastSound = 0.0

    private func checkSounds() {
        var now: [String: (needs: Bool, state: String, workStart: Double)] = [:]
        var finished = false, needs = false
        for a in model.actors {
            now[a.key] = (a.needsYou || a.asking, a.state, a.workStart)
            guard let before = lastStates[a.key] else { continue }   // new on the bar: no sound
            if (a.needsYou || a.asking) && !before.needs {
                needs = true
                model.bridge.notify(kind: a.asking ? "question" : "permission", project: a.project, host: a.host)
            }
            if a.state == "done" && before.state != "done" {
                finished = true
                // Only turns that ran a while: a quick answer isn't worth a message on your phone.
                let mins = before.workStart > 0 ? Int((Date().timeIntervalSince1970 - before.workStart) / 60) : 0
                if mins >= 2 { model.bridge.notify(kind: "done", project: a.project, host: a.host, minutes: mins) }
            }
        }
        lastStates = now
        let t = CACurrentMediaTime()
        guard soundsOn, needs || finished, t - lastSound > 2 else { return }
        lastSound = t
        NSSound(named: needs ? "Tink" : "Glass")?.play()
    }

    @objc private func toggleSounds(_ sender: NSMenuItem) {
        soundsOn.toggle()
        sender.state = soundsOn ? .on : .off
    }

    private func openClaude() {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: CommandCatalog.desktopBundleId).first {
            app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CommandCatalog.desktopBundleId) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func setPage(_ p: Page) {
        if p != .status, !approvalView.isHidden { closeApproval() }
        if p != .status, !replyView.isHidden { closeReply() }
        page = p
        fullView.isHidden = p != .status
        commandsPage.isHidden = p != .commands
        sessionsPage.isHidden = p != .sessions
        statsView.isHidden = p != .stats
        nav.selectedSegment = p.rawValue
        switch p {
        case .commands: loadCommands()
        case .stats: today.refresh(ifOlderThan: 5)
        case .sessions: lastSessionsRefresh = CACurrentMediaTime(); sessionsPage.setEntries(model.sessionEntries())
        case .status: break
        }
    }

    @objc private func navChanged(_ sender: NSSegmentedControl) {
        setPage(Page(rawValue: sender.selectedSegment) ?? .status)
    }

    /// The commands for the session you'd be typing into (its app decides which built-ins apply).
    private func loadCommands() {
        let target = model.commandTarget()
        let desktop = target.app?.bundleIdentifier == CommandCatalog.desktopBundleId
            || (target.meta.count > 2 && target.meta[2] == CommandCatalog.desktopBundleId)
            // No terminal in the VS Code / Cursor extension panel or the Claude app: leave out terminal-only commands.
            || (target.meta.count > 7 && ["claude-vscode", "claude-desktop"].contains(target.meta[7]))
        let project = target.meta.count > 6 ? target.meta[6].split(separator: " ").map(String.init) : []
        allCommands = CommandCatalog.load(desktop: desktop, projectCommands: project)
        applyFilter()
    }

    /// Types "/name" into the app running Claude (bringing it forward first), and Return if that's on.
    private func send(_ cmd: SlashCommand) {
        guard KeyTyper.allowed else {
            KeyTyper.requestAccess()
            commandsPage.toast("Allow Claude Buddy in Settings → Privacy & Security → Accessibility, then tap again", seconds: 5)
            return
        }
        guard let app = model.commandTarget().app else {
            commandsPage.toast("No Claude session found. Start Claude first")
            return
        }
        CommandUsage.tapped(cmd.name)
        let text = "/" + cmd.name, run = runCommands
        let erase = typedQuery.map { $0.count + 1 } ?? 0   // replace the "/ad" already in the input
        let name = app.localizedName ?? "Claude"
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        }
        // Only type once that app is really in front, so keystrokes never land somewhere else.
        func attempt(_ n: Int) {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                DispatchQueue.main.asyncAfter(deadline: .now() + (n == 0 ? 0 : 0.15)) { [weak self] in
                    KeyTyper.type(text, pressReturn: run, erase: erase) {
                        self?.commandsPage.toast(run ? "Ran \(text) in \(name)" : "Typed \(text) in \(name). Press Return to run it")
                    }
                }
            } else if n < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { attempt(n + 1) }
            } else {
                commandsPage.toast("Couldn't bring \(name) to the front. Click it, then tap again")
            }
        }
        attempt(0)
    }

    @objc func showBar() {
        guard !asleep else { return }
        if let island { island.show() } else { PrivateTouchBar.present(bar, trayId: trayId) }
    }
    @objc func hideBar() {
        if let island { island.hide() } else { PrivateTouchBar.minimize(bar) }
    }

    // MARK: Touch Bar or top of screen

    var island: Island?
    /// Show Claude Buddy at the top of the screen (the island) instead of on the Touch Bar.
    /// Always on for Macs without a Touch Bar.
    var useScreenTop: Bool {
        get { !Hardware.hasTouchBar || (UserDefaults.standard.object(forKey: "useScreenTop") as? Bool ?? false) }
        set { UserDefaults.standard.set(newValue, forKey: "useScreenTop") }
    }

    @objc private func toggleScreenTop(_ sender: NSMenuItem) {
        useScreenTop.toggle()
        relaunch()
    }

    /// Switching between the Touch Bar and the island takes a fresh start.
    private func relaunch() {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    @objc private func toggleKeep(_ sender: NSMenuItem) {
        keepShowing.toggle()
        sender.state = keepShowing ? .on : .off
        if keepShowing { showBar() }
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: id)
        switch id {
        case mainId: item.view = pageHost
        case navId: item.view = nav
        case newId: item.view = newButton
        case micId:
            micButton.target = self
            micButton.action = #selector(toggleDictation)
            micButton.widthAnchor.constraint(equalToConstant: 40).isActive = true
            item.view = micButton
        default: return nil
        }
        return item
    }

    // MARK: Menu bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = true   // macOS remembers it hidden from the last time Claude wasn't running
        statusItem.button?.image = Self.menuIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(withTitle: useScreenTop ? "Show Claude Buddy" : "Show on Touch Bar", action: #selector(showBar), keyEquivalent: "").target = self
        menu.addItem(withTitle: useScreenTop ? "Hide Claude Buddy" : "Hide from Touch Bar", action: #selector(hideBar), keyEquivalent: "").target = self
        if Hardware.hasTouchBar {
            let top = menu.addItem(withTitle: "Show at top of screen instead", action: #selector(toggleScreenTop(_:)), keyEquivalent: "")
            top.target = self
            top.state = useScreenTop ? .on : .off
        }
        if useScreenTop { keepItem.title = "Keep showing" }
        keepItem.action = #selector(toggleKeep(_:))
        keepItem.target = self
        keepItem.state = keepShowing ? .on : .off
        menu.addItem(keepItem)
        let auto = menu.addItem(withTitle: "Pop up when status changes", action: #selector(toggleAuto(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = autoShow ? .on : .off
        let run = menu.addItem(withTitle: "Run slash commands right away", action: #selector(toggleRun(_:)), keyEquivalent: "")
        run.target = self
        run.state = runCommands ? .on : .off
        let snd = menu.addItem(withTitle: "Töne bei fertig / Freigabe", action: #selector(toggleSounds(_:)), keyEquivalent: "")
        snd.target = self
        snd.state = soundsOn ? .on : .off
        let only = menu.addItem(withTitle: "Only while Claude is running", action: #selector(toggleOnlyWithClaude(_:)), keyEquivalent: "")
        only.target = self
        only.state = onlyWithClaude ? .on : .off
        menu.addItem(.separator())
        let previewMenu = NSMenu()
        for (i, (title, _)) in Self.previews.enumerated() {
            if title.isEmpty { previewMenu.addItem(.separator()); continue }
            let it = previewMenu.addItem(withTitle: title, action: #selector(preview(_:)), keyEquivalent: "")
            it.target = self
            it.tag = i
        }
        let p = menu.addItem(withTitle: "Preview animation", action: nil, keyEquivalent: "")
        menu.setSubmenu(previewMenu, for: p)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Claude Buddy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    /// What doesn't work right now (shown as a warning on the bar and listed in the menu).
    var problems: [String] {
        var p = model.bridge.problems
        if !AXIsProcessTrusted() { p.append("Bedienungshilfen fehlen: Diktat und Befehle gehen nicht") }
        return p
    }

    private var dynamicItems: [NSMenuItem] = []

    func menuWillOpen(_ menu: NSMenu) {
        let s = model.scene()
        statusLine.title = "\(s.title.trimmingCharacters(in: CharacterSet(charactersIn: "."))) — \(s.subtitle)"
        // Open permissions (works even if the Touch Bar part ever stops working) and problems, on top.
        dynamicItems.forEach { menu.removeItem($0) }
        dynamicItems = []
        var at = 1
        func add(_ item: NSMenuItem) { menu.insertItem(item, at: at); dynamicItems.append(item); at += 1 }
        for text in problems {
            let i = NSMenuItem(title: "⚠︎ " + text, action: nil, keyEquivalent: ""); i.isEnabled = false; add(i)
        }
        for q in model.bridge.requests {
            let head = "\(q.project) · \(q.host): \(q.detail.isEmpty ? q.tool : q.detail)"
            let item = NSMenuItem(title: String(head.prefix(70)), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            if q.approvable {
                let yes = sub.addItem(withTitle: "Ja, einmal erlauben", action: #selector(menuDecide(_:)), keyEquivalent: "")
                yes.target = self; yes.representedObject = (q, true)
            }
            let no = sub.addItem(withTitle: "Nein", action: #selector(menuDecide(_:)), keyEquivalent: "")
            no.target = self; no.representedObject = (q, false)
            let app = sub.addItem(withTitle: "In der Claude-App öffnen", action: #selector(openClaudeFromMenu), keyEquivalent: "")
            app.target = self
            item.submenu = sub
            add(item)
        }
        if at > 1 { add(.separator()) }
    }

    @objc private func menuDecide(_ sender: NSMenuItem) {
        guard let (q, allow) = sender.representedObject as? (Bridge.Request, Bool) else { return }
        model.bridge.decide(q, allow: allow)
    }

    @objc private func openClaudeFromMenu() { openClaude() }



    @objc private func toggleAuto(_ sender: NSMenuItem) {
        autoShow.toggle()
        sender.state = autoShow ? .on : .off
    }

    @objc private func toggleRun(_ sender: NSMenuItem) {
        runCommands.toggle()
        sender.state = runCommands ? .on : .off
    }

    private static let previews: [(String, (Mood, StatusModel.PreviewExtras))] = {
        typealias X = StatusModel.PreviewExtras
        return [
            ("Idle", (.idle, X())),
            ("Sleeping (night)", (.idle, X(night: true))),
            ("Needs you", (.waiting, X())),
            ("", (.idle, X())),
            ("Working: building", (.working, X(activity: .build))),
            ("Working: reading", (.working, X(activity: .read))),
            ("Working: writing", (.working, X(activity: .write))),
            ("Working: command", (.working, X(activity: .command))),
            ("Working: web", (.working, X(activity: .web))),
            ("Working: searching", (.working, X(activity: .search))),
            ("Working: subagents", (.working, X(activity: .agent))),
            ("Working: thinking", (.working, X(activity: .think))),
            ("Coffee break (10+ min)", (.working, X(activity: .command, workSecs: 650))),
            ("Tired and sweating (30+ min, context full)", (.working, X(activity: .build, heavy: true, workSecs: 1900))),
            ("", (.idle, X())),
            ("Done", (.done, X())),
            ("Done: commit", (.done, X(celebration: .commit))),
            ("Done: push", (.done, X(celebration: .push))),
            ("Done: tests", (.done, X(celebration: .tests))),
        ]
    }()

    @objc private func preview(_ sender: NSMenuItem) {
        guard Self.previews.indices.contains(sender.tag) else { return }
        let (m, extras) = Self.previews[sender.tag].1
        showBar()
        setPage(.status)
        model.startPreview(m, extras: extras)
        island?.peek(m == .done ? 20 : 12)   // open the island for as long as the preview plays
    }

    private static func menuIcon() -> NSImage {
        let img = NSImage(size: NSSize(width: 26, height: 18), flipped: true) { r in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            Renderer.draw(c, bounds: r.insetBy(dx: 0, dy: 0), scene: Scene(mood: .idle, t: 0, title: "", subtitle: ""), compact: true)
            return true
        }
        return img
    }
}

// `TouchbarClaude --version` style CLI flags are not needed; just run the app.
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
