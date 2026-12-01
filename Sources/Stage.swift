import Cocoa
import QuartzCore

// "Bühne": with several sessions (on this Mac and others), the one that needs you stands big on the
// left with a speech bubble; all the others wait small in a queue on the right, with a badge for
// open permission requests. Tapping a Claude with a badge opens its request (ApprovalView).

/// One Claude session, from this Mac's hook files or from another Mac via the bridge.
struct Actor {
    var key: String          // session id
    var host: String
    var project: String
    var state: String        // idle | working | waiting | done
    var updated: Double
    var remote: Bool
    var ctx: Int?
    var workStart: Double = 0
    var tool = ""
    var subagents = 0
    var bg = 0               // background tasks still running (Bash in the background, background agents)
    /// Everything that still runs for this session: subagents plus background tasks.
    var helpers: Int { subagents + bg }
    var parent = ""          // the session that started this one (a sub-chat)
    var subChats = 0         // sessions this one started that are still around
    var offline = false
    /// Working on one turn for this long: a little clock shows (stuck? or just a big task).
    var longRunning: Bool { state == "working" && workStart > 0 && Date().timeIntervalSince1970 - workStart > 20 * 60 }
    var pending: [Bridge.Request] = []
    var needsYou: Bool { !pending.isEmpty || state == "waiting" }
    /// Claude asked you something in the chat and waits for your answer there (not a permission).
    var asking: Bool { state == "asking" && pending.isEmpty }
}

extension StatusModel {
    /// A session nobody touched for this long leaves the bar (it comes back with its next prompt).
    static let idleHide: Double = 5 * 60
    static let localHost: String = ProcessInfo.processInfo.hostName.components(separatedBy: ".").first ?? "Mac"

    /// Every live session, most urgent first: open requests (oldest first), waiting, working, the rest.
    /// Screenshot mode (`defaults write com.touchbarclaude.app demo -bool YES`): only sessions whose id starts
    /// with "demo-" (sent with curl, see docs/demo.sh); host "MacBook" counts as this Mac.
    static var demo: Bool { UserDefaults.standard.bool(forKey: "demo") }

    var actors: [Actor] {
        let now = Date().timeIntervalSince1970
        let demo = Self.demo
        var out: [Actor] = (demo ? [] : sessions).compactMap { s in
            if s.state == "working", now - s.updated > Self.staleWorking { return nil }
            let bg = backgroundTasks(meta(s.id).first ?? "")
            if bg == 0, !["working", "waiting", "asking"].contains(s.state), now - s.updated > Self.idleHide { return nil }   // finished and left alone
            let m = meta(s.id)
            let folder = m.count > 4 && !m[4].isEmpty ? m[4] : (m.count > 1 ? (m[1] as NSString).lastPathComponent : "Claude")
            let project = m.first.flatMap { titleOf(transcript: $0) } ?? folder
            var a = Actor(key: s.id, host: Self.localHost, project: project, state: s.state, updated: s.updated, remote: false,
                          workStart: s.state == "done" ? s.since : s.workStart, tool: s.tool)
            a.bg = bg
            return a
        }
        for r in bridge.remote.values {
            if demo != r.session.hasPrefix("demo-") { continue }
            if r.state == "working", now - r.updated > Self.staleWorking { continue }
            if r.bg == 0, !["working", "waiting", "asking"].contains(r.state), now - r.updated > Self.idleHide { continue }
            out.append(Actor(key: r.session, host: r.host, project: r.project, state: r.state, updated: r.updated,
                             remote: r.host != Self.localHost && !(demo && r.host == "MacBook"), ctx: r.ctx,
                             workStart: r.state == "done" ? r.updated : r.workStart, tool: r.tool, bg: r.bg, parent: r.parent))
        }
        for q in bridge.requests where demo == q.session.hasPrefix("demo-") {
            if let i = out.firstIndex(where: { $0.key == q.session }) {
                out[i].pending.append(q)
            } else {   // a request from a session we have no status for yet
                out.append(Actor(key: q.session, host: q.host, project: q.project, state: "waiting", updated: q.created,
                                 remote: q.host != Self.localHost, pending: [q]))
            }
        }
        for i in out.indices where out[i].state == "waiting" && out[i].pending.isEmpty {
            if let gone = bridge.abandoned[out[i].key], gone >= out[i].updated { out[i].state = "idle" }
        }
        for i in out.indices where !out[i].remote && out[i].parent.isEmpty { out[i].parent = parentOf(out[i].key) }
        let keys = Set(out.map(\.key))
        for i in out.indices {
            if !keys.contains(out[i].parent) { out[i].parent = "" }   // its parent isn't on the bar
            out[i].subChats = out.filter { $0.parent == out[i].key }.count
            out[i].subagents = bridge.subagents[out[i].key] ?? 0
            out[i].offline = out[i].remote && (bridge.offlineHosts.contains(Bridge.hostKey(out[i].host))
                                               || (demo && out[i].host.hasPrefix("offline")))
        }
        func rank(_ a: Actor) -> Int {
            if !a.pending.isEmpty { return 0 }
            switch a.state { case "waiting": return 1; case "asking": return 2; case "working": return 3; case "done": return 4; default: return 5 }
        }
        return out.sorted {
            let (r0, r1) = (rank($0), rank($1))
            if r0 != r1 { return r0 < r1 }
            if r0 == 0 { return $0.pending[0].created < $1.pending[0].created }
            return $0.updated > $1.updated
        }
    }

    /// Context tokens of a session: sent along by other Macs, read from the transcript here (cached 3 s).
    func context(_ a: Actor) -> Int? {
        if let c = a.ctx { return c }
        guard !a.remote else { return nil }
        let now = CACurrentMediaTime()
        if let hit = ctxCache[a.key], now - hit.at < 3 { return hit.value }
        let m = meta(a.key)
        let v = m.first.flatMap { $0.isEmpty ? nil : reader.details(transcript: $0)?.contextTokens }
        ctxCache[a.key] = (now, v)
        return v
    }

    /// Background tasks of a local session still running: started ids ("backgroundTaskId") minus finished
    /// ones ("<task-id>…</task-id>"), same rule as `tbc-bridge.sh bg`. Cached by file size.
    func backgroundTasks(_ path: String) -> Int {
        guard !path.isEmpty, let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? UInt64 else { return 0 }
        if let c = bgCache[path], c.size == size { return c.count }
        var count = 0
        if let data = FileManager.default.contents(atPath: path), let text = String(data: data, encoding: .utf8) {
            func ids(_ pattern: String) -> Set<String> {
                guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
                let ns = text as NSString
                return Set(re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) })
            }
            count = ids(#""backgroundTaskId":"([A-Za-z0-9_-]+)""#).subtracting(ids(#"<task-id>([A-Za-z0-9_-]+)</task-id>"#)).count
        }
        bgCache[path] = (size, count)
        return count
    }

    /// The chat's title as the Claude app shows it (last "custom-title" record), cached by file size.
    func titleOf(transcript path: String) -> String? {
        guard !path.isEmpty, let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? UInt64 else { return nil }
        if let c = titleCache[path], c.size == size { return c.title }
        var title = titleCache[path]?.title
        if let h = FileHandle(forReadingAtPath: path) {
            // Titles are written near the start and again when renamed: look at both ends.
            var chunks = [h.readData(ofLength: 65_536)]
            if size > 65_536 { try? h.seek(toOffset: size > 400_000 ? size - 400_000 : 65_536); chunks.append(h.readDataToEndOfFile()) }
            try? h.close()
            for d in chunks {
                for line in (String(data: d, encoding: .utf8) ?? "").split(separator: "\n") where line.contains("\"custom-title\"") {
                    if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                       let t = o["customTitle"] as? String, !t.isEmpty { title = t }
                }
            }
        }
        titleCache[path] = (size, title)
        return title
    }

    /// Parent session of a local sub-chat: first line of its transcript ("derived-from"), cached.
    func parentOf(_ key: String) -> String {
        if let p = parentCache[key] { return p }
        var p = ""
        if let path = meta(key).first, !path.isEmpty, let h = FileHandle(forReadingAtPath: path) {
            let d = h.readData(ofLength: 4096); try? h.close()
            if let line = String(data: d, encoding: .utf8)?.split(separator: "\n").first,
               let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
               o["type"] as? String == "derived-from",
               let id = (o["sessions"] as? [[String: Any]])?.first?["id"] as? String { p = id }
            parentCache[key] = p   // only cache once the transcript exists
        }
        return p
    }

    var anyoneNeedsYou: Bool { !bridge.requests.isEmpty || actors.contains { $0.needsYou } }
}

// MARK: - Drawing the stage

enum StageRenderer {
    static let itemW: CGFloat = 28
    static let paper = NSColor(srgbRed: 0xF4 / 255, green: 0xF1 / 255, blue: 0xEA / 255, alpha: 1)
    static let ink = NSColor(srgbRed: 0x2A / 255, green: 0x1B / 255, blue: 0x16 / 255, alpha: 1)
    static let badge = NSColor(srgbRed: 0xE2 / 255, green: 0x4B / 255, blue: 0x4A / 255, alpha: 1)

    static func tint(_ a: Actor) -> CGColor {
        if a.offline { return CGColor(gray: 0.45, alpha: 1) }   // its Mac sleeps or is away
        return a.remote ? Renderer.remoteTint : Renderer.localTint
    }

    /// Context window in use, 0...1 (200k window, or 1M once a session went past 200k).
    static func contextFill(_ tokens: Int?) -> Double? {
        guard let t = tokens, t > 0 else { return nil }
        return min(1, Double(t) / Double(t > 200_000 ? 1_000_000 : 200_000))
    }

    /// The big Claude's subagents: tiny busy Claudes at its feet.
    static func drawMinis(_ c: CGContext, _ a: Actor, x: CGFloat, y: CGFloat, t: Double) {
        guard a.helpers > 0 else { return }
        style(a)
        for i in 0..<min(a.helpers, 4) {
            Renderer.draw(c, bounds: CGRect(x: x + CGFloat(i) * 14, y: y, width: 19, height: 11),   // room for the hammer
                          scene: Scene(mood: .working, t: t + Double(i) * 0.3, title: "", subtitle: ""), compact: true)
        }
        unstyle()
    }

    /// Under a Claude: a thin bar for its context, tiny Claudes for its subagents, a clock if it runs long.
    static func drawExtras(_ c: CGContext, _ a: Actor, body r: CGRect, ctx: Int?, t: Double) {
        if let f = contextFill(ctx) {
            let bar = CGRect(x: r.minX + 2, y: r.maxY + 2, width: r.width - 4, height: 2)
            c.setFillColor(CGColor(gray: 1, alpha: 0.18)); c.fill(bar)
            c.setFillColor(f > 0.8 ? NSColor.systemOrange.cgColor : CGColor(gray: 1, alpha: 0.75))
            c.fill(CGRect(x: bar.minX, y: bar.minY, width: bar.width * f, height: bar.height))
        }
        if a.helpers > 0 {
            style(a)
            for i in 0..<min(a.helpers, 3) {
                let s = CGRect(x: r.maxX + 1 + CGFloat(i) * 13, y: r.maxY - 10, width: 17, height: 10)   // room for the hammer
                Renderer.draw(c, bounds: s, scene: Scene(mood: .working, t: t + Double(i) * 0.3, title: "", subtitle: ""), compact: true)
            }
            unstyle()
            if a.helpers > 3 {
                NSAttributedString(string: "+\(a.helpers - 3)", attributes: [.font: NSFont.systemFont(ofSize: 8), .foregroundColor: NSColor(white: 1, alpha: 0.7)])
                    .draw(at: NSPoint(x: r.maxX + 41, y: r.maxY - 10))
            }
        }
        if a.longRunning, let clock = NSImage(systemSymbolName: "clock", accessibilityDescription: "läuft lange") {
            clock.withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))?
                .draw(in: NSRect(x: r.minX - 2, y: r.minY - 6, width: 9, height: 9))
        }
    }

    /// Each chat gets its own hat colour (stable for the session), so you can tell them apart.
    static let hats: [CGColor] = [0x8BD17C, 0xF2C14E, 0xE86FA8, 0x9B8CE8, 0x4FC3B0, 0xF4F1EA].map {
        CGColor(srgbRed: CGFloat(($0 >> 16) & 0xFF) / 255, green: CGFloat(($0 >> 8) & 0xFF) / 255, blue: CGFloat($0 & 0xFF) / 255, alpha: 1)
    }
    static func hat(_ a: Actor) -> CGColor {
        var h: UInt32 = 5381
        for b in a.key.utf8 { h = (h &* 33) &+ UInt32(b) }   // djb2: same colour on every launch
        return hats[Int(h % UInt32(hats.count))]
    }
    static func style(_ a: Actor) {
        Renderer.tint = tint(a); Renderer.hat = hat(a)
        Renderer.signIsQuestion = a.asking
        Renderer.signColor = a.asking ? Renderer.questionColor : Renderer.permissionColor
    }
    static func unstyle() { Renderer.tint = Renderer.localTint; Renderer.hat = nil }

    /// A question shows its bubble for 30 s after it was asked (or after you tap its Claude); then only
    /// the hopping blue "?" stays, so an unanswered question doesn't fill the bar for good.
    static let askBubbleFor: Double = 30
    static func askFresh(_ a: Actor, selected: String?, selectedAt: Double) -> Bool {
        a.asking && (Date().timeIntervalSince1970 - a.updated < askBubbleFor
                     || (a.key == selected && CACurrentMediaTime() - selectedAt < askBubbleFor))
    }

    /// Who stands big: the one you just tapped (for 20 s), else whoever needs you, else a fresh question,
    /// else your last pick, else the most recently active.
    static func focus(_ acts: [Actor], selected: String?, selectedAt: Double) -> Actor? {
        let picked = acts.first { $0.key == selected }
        if let p = picked, CACurrentMediaTime() - selectedAt < 20 { return p }
        return acts.first { $0.needsYou } ?? acts.first { askFresh($0, selected: selected, selectedAt: selectedAt) }
            ?? picked ?? acts.first { $0.state == "working" } ?? acts.first   // a quiet question steps back into the row
    }

    /// The queue: whoever needs you first, the rest in a fixed order so they don't jump around.
    static func queueOrder(_ acts: [Actor]) -> [Actor] {
        // Sub-chats line up right behind their parent; families with someone waiting come first.
        let keys = Set(acts.map(\.key))
        let tops = acts.filter { $0.parent.isEmpty || !keys.contains($0.parent) }
        func needs(_ a: Actor) -> Bool { a.needsYou || a.asking || acts.contains { $0.parent == a.key && ($0.needsYou || $0.asking) } }
        let sortedTops = tops.sorted {
            if needs($0) != needs($1) { return needs($0) }
            return ($0.host, $0.project, $0.key) < ($1.host, $1.project, $1.key)
        }
        return sortedTops.flatMap { top in [top] + acts.filter { $0.parent == top.key }.sorted { $0.key < $1.key } }
    }

    static func statusScene(_ a: Actor, model: StatusModel, t: Double) -> Scene {
        let now = Date().timeIntervalSince1970
        var title = a.project
        if a.remote { title += " · \(a.host)" }
        var parts: [String] = []
        if a.asking {
            return Scene(mood: .waiting, t: t, title: title, subtitle: "wartet auf deine Antwort")
        }
        switch a.state == "done" ? .done : mood(a) {
        case .working:
            parts.append(StatusModel.label(for: a.tool))
            if a.workStart > 0 { parts.append(StatusModel.duration(now - a.workStart)) }
        case .done:
            parts.append(a.workStart > 0 ? "fertig vor \(StatusModel.duration(now - a.workStart))" : "fertig")
        default:
            parts.append("bereit")
        }
        let ctx = model.context(a)
        if a.subagents > 0 { parts.append(a.subagents == 1 ? "1 Subagent" : "\(a.subagents) Subagenten") }
        if a.bg > 0 { parts.append(a.bg == 1 ? "1 Hintergrundaufgabe" : "\(a.bg) Hintergrundaufgaben") }
        if a.subChats > 0 { parts.append(a.subChats == 1 ? "1 Sub-Chat" : "\(a.subChats) Sub-Chats") }
        if !a.parent.isEmpty { parts.append("Sub-Chat") }
        if a.offline { parts.append("\(a.host) offline") }
        if let k = ctx, k > 0 { parts.append("Kontext \(k >= 1000 ? "\(k / 1000)k" : "\(k)")") }
        return Scene(mood: mood(a), t: t, title: title, subtitle: parts.joined(separator: " · "))
    }

    static func statusWidth(_ s: Scene) -> CGFloat {
        NSAttributedString(string: s.title, attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold)]).size().width
            + NSAttributedString(string: s.subtitle, attributes: [.font: NSFont.systemFont(ofSize: 12)]).size().width + 20
    }

    static func mood(_ a: Actor) -> Mood {
        if a.needsYou || a.asking { return .waiting }
        if a.bg > 0, a.state != "working" { return .working }   // turn over, but something still runs in the background
        switch a.state {
        case "working": return .working
        // Celebrate for a short while, then just stand there (still on the bar, still tappable).
        case "done": return Date().timeIntervalSince1970 - a.workStart < StatusModel.doneHold ? .done : .idle
        default: return .idle
        }
    }

    static func where_(_ a: Actor) -> String { a.remote ? " (\(a.host))" : "" }

    static func bubbleText(_ a: Actor) -> String {
        let n = a.pending.count
        let subs = a.subagents > 0 ? " · \(a.subagents) Subagent\(a.subagents == 1 ? "" : "en")" : ""
        if n == 1 { return "\(a.project)\(where_(a)) braucht eine Freigabe\(subs) · tippen" }
        if n > 1 { return "\(a.project)\(where_(a)) hat \(n) Freigaben · tippen" }
        if a.asking { return "\(a.project)\(where_(a)) hat eine Rückfrage · tippen öffnet Claude" }
        if a.remote { return "\(a.project)\(where_(a)) braucht dich" }
        return "\(a.project) braucht dich · tippen öffnet Claude"
    }


    /// A Claude's slot: wider when it has subagents, so their tiny Claudes fit beside it.
    static func slot(_ a: Actor) -> CGFloat { itemW + CGFloat(min(a.helpers, 3)) * 13 + (a.helpers > 0 ? 4 : 0) }

    /// Which Claudes fit into `maxW` from `offset` on, and whether a "+N" key is needed.
    static func fitting(_ acts: [Actor], maxW: CGFloat, offset: Int) -> (shown: ArraySlice<Actor>, more: Int) {
        guard !acts.isEmpty else { return ([], 0) }
        let start = offset % acts.count
        let rotated = Array(acts[start...] + acts[..<start])
        var w: CGFloat = 0, n = 0
        for a in rotated {
            let need = slot(a) + (n + 1 < rotated.count ? 30 : 0)   // keep room for "+N"
            if w + need > maxW, n > 0 { break }
            w += slot(a); n += 1
        }
        return (rotated.prefix(n), rotated.count - n)
    }

    static func queueWidth(_ acts: [Actor], maxW: CGFloat, offset: Int) -> CGFloat {
        let f = fitting(acts, maxW: maxW, offset: offset)
        return f.shown.reduce(0) { $0 + slot($1) } + (f.more > 0 ? 30 : 0)
    }

    /// The queue, left to right from `x0` (right after the bubble or status text). Records where
    /// each Claude is, for taps.
    static func drawQueue(_ c: CGContext, x0: CGFloat, maxW: CGFloat, height: CGFloat, others: [Actor], t: Double,
                          offset: Int = 0, ctx: (Actor) -> Int?, hits: inout [(CGRect, String)]) {
        guard !others.isEmpty else { return }
        let (shown, more) = fitting(others, maxW: maxW, offset: offset)
        var x = x0
        for a in shown {
            // Wider than the body: the "?" and the arms reach out to the right and must not be clipped.
            let child = !a.parent.isEmpty
            if child {   // sub-chat: a thin line back to its parent, and drawn a bit smaller
                c.setFillColor(CGColor(gray: 1, alpha: 0.3))
                c.fill(CGRect(x: x - 8, y: 20, width: 10, height: 1))
            }
            let r = child ? CGRect(x: x + 3, y: 9, width: itemW - 8, height: 14) : CGRect(x: x, y: 5, width: itemW - 2, height: 18)
            style(a)
            let m = mood(a)
            // Small ones show what they do (hammer while working), so you see at a glance who is busy.
            Renderer.draw(c, bounds: r, scene: Scene(mood: m == .done ? .idle : m, t: t, title: "", subtitle: ""), compact: true)
            unstyle()
            drawExtras(c, a, body: r, ctx: ctx(a), t: t)
            if !a.pending.isEmpty { drawBadge("\(a.pending.count)", at: CGPoint(x: r.maxX - 2, y: 6)) }

            hits.append((CGRect(x: x, y: 0, width: slot(a), height: height), a.key))
            x += slot(a)
        }
        if more > 0 {   // tap: show the next ones
            let s = NSAttributedString(string: "+\(more)", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.75)])
            let box = NSRect(x: x + 2, y: 6, width: 26, height: 18)
            NSColor(white: 1, alpha: 0.12).setFill()
            NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
            s.draw(at: NSPoint(x: box.midX - s.size().width / 2, y: box.midY - s.size().height / 2))
            hits.append((box.insetBy(dx: -2, dy: -6), "+more"))
        }
    }

    /// Blue: a question for you in the chat (red badges are permissions).
    static let askColor = NSColor(srgbRed: 0x37 / 255, green: 0x8A / 255, blue: 0xDD / 255, alpha: 1)

    static func drawBadge(_ text: String, at p: CGPoint, color: NSColor = badge) {
        let r = NSRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)
        color.setFill()
        NSBezierPath(ovalIn: r).fill()
        let s = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: NSColor.white])
        s.draw(at: NSPoint(x: r.midX - s.size().width / 2, y: r.midY - s.size().height / 2))
    }

    static func bubbleWidth(_ text: String) -> CGFloat {
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)]).size().width + 24
    }

    /// Big Claude + speech bubble (as wide as its text, at most `bounds`) for the session that needs you.
    /// Returns where the bubble ends.
    static func drawFocus(_ c: CGContext, bounds: CGRect, focus a: Actor, text: String, t: Double) -> CGFloat {
        style(a)
        Renderer.draw(c, bounds: CGRect(x: bounds.minX, y: 0, width: 46, height: bounds.height),
                      scene: Scene(mood: .waiting, t: t, title: "", subtitle: ""), compact: true)
        unstyle()
        let w = min(bubbleWidth(text), bounds.width - 50)
        drawBubble(bounds: NSRect(x: bounds.minX + 50, y: 4, width: w, height: 22), text: text, mono: false,
                   kind: a.asking ? .question : .permission)
        return bounds.minX + 50 + w
    }

    /// Bubble colour says what kind of thing it is, before you read it: red = permission, blue = question.
    enum BubbleKind { case permission, question }
    static func drawBubble(bounds r: NSRect, text: String, mono: Bool, kind: BubbleKind = .permission) {
        guard r.width > 30 else { return }
        let (fill, textColor): (NSColor, NSColor) = kind == .question
            ? (NSColor(srgbRed: 0xB5 / 255, green: 0xD4 / 255, blue: 0xF4 / 255, alpha: 1), NSColor(srgbRed: 0x04 / 255, green: 0x2C / 255, blue: 0x53 / 255, alpha: 1))
            : (NSColor(srgbRed: 0xF7 / 255, green: 0xC1 / 255, blue: 0xC1 / 255, alpha: 1), NSColor(srgbRed: 0x50 / 255, green: 0x13 / 255, blue: 0x13 / 255, alpha: 1))
        fill.setFill()
        NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11).fill()
        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: r.minX + 2, y: r.midY - 4))
        tail.line(to: NSPoint(x: r.minX - 5, y: r.midY + 1))
        tail.line(to: NSPoint(x: r.minX + 4, y: r.midY + 3))
        tail.fill()
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let font = mono ? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) : NSFont.systemFont(ofSize: 12)
        let s = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: textColor, .paragraphStyle: para])
        let h = s.size().height
        s.draw(with: NSRect(x: r.minX + 10, y: r.midY - h / 2, width: r.width - 20, height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

// MARK: - Approving a request

/// Shown over the status page after tapping a Claude with a badge: what it wants to do, Nein / Ja.
/// "Ja" only appears when the bar can show the whole thing and the hook found nothing risky;
/// otherwise the right button is "In App" and the decision is made in Claude's own dialog.
final class ApprovalView: NSView {
    var request: Bridge.Request? { didSet { refresh() } }
    var actor: Actor?
    var onDecide: ((Bridge.Request, Bool) -> Void)?
    var onInApp: (() -> Void)?
    var onClose: (() -> Void)?
    private let no = NSButton(title: "Nein", target: nil, action: nil)
    private let yes = NSButton(title: "Ja", target: nil, action: nil)
    private var canApprove = false
    private var shownAt = 0.0
    static let detailFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for b in [no, yes] {
            b.target = self
            b.font = .systemFont(ofSize: 13, weight: .medium)
            addSubview(b)
        }
        no.action = #selector(tapNo)
        yes.action = #selector(tapYes)
        // Tapping the text closes the view. Its own layer, so it can never swallow a tap on the buttons.
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapText))
        tap.allowedTouchTypes = .direct
        textArea.addGestureRecognizer(tap)
        addSubview(textArea, positioned: .below, relativeTo: no)
    }
    private let textArea = NSView()
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    var expired: Bool { CACurrentMediaTime() - shownAt > 30 }   // nobody tapped: go back to the stage

    private var textRect: NSRect { NSRect(x: 50, y: 0, width: max(0, bounds.width - 50 - 2 * 58 - 6), height: bounds.height) }

    private func refresh() {
        shownAt = CACurrentMediaTime()
        guard let q = request else { return }
        let fits = NSAttributedString(string: q.detail, attributes: [.font: Self.detailFont]).size().width <= textRect.width - 20
        canApprove = q.approvable && fits
        yes.title = canApprove ? "Ja" : "In App"
        yes.bezelColor = canApprove ? NSColor(srgbRed: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255, alpha: 1) : nil
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        textArea.frame = NSRect(x: 0, y: 0, width: textRect.maxX, height: bounds.height)
        no.frame = NSRect(x: bounds.maxX - 2 * 58, y: 0, width: 54, height: 30)
        yes.frame = NSRect(x: bounds.maxX - 58, y: 0, width: 58, height: 30)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext, let q = request else { return }
        let t = CACurrentMediaTime() - shownAt
        Renderer.tint = (actor?.remote ?? (q.host != StatusModel.localHost)) ? Renderer.remoteTint : Renderer.localTint
        Renderer.hat = actor.map(StageRenderer.hat)
        Renderer.draw(c, bounds: NSRect(x: 0, y: 0, width: 46, height: bounds.height),
                      scene: Scene(mood: .waiting, t: t, title: "", subtitle: ""), compact: true)
        StageRenderer.unstyle()
        let r = textRect
        // Two lines: who asks (small), then exactly what (monospaced). A bubble wouldn't fit both.
        let head = q.host == StatusModel.localHost ? "\(q.project) · \(q.tool)" : "\(q.project) · \(q.host) · \(q.tool)"
        let why = q.destructive ? " · riskant, nur in der App" : (canApprove || q.approvable ? "" : " · nur in der App")
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle
        NSAttributedString(string: head + why, attributes: [.font: NSFont.systemFont(ofSize: 10), .paragraphStyle: para,
                                                         .foregroundColor: NSColor(white: 1, alpha: 0.6)])
            .draw(with: NSRect(x: r.minX, y: 1, width: r.width, height: 13), options: [.usesLineFragmentOrigin])
        let detail = q.detail.isEmpty ? q.tool : q.detail.replacingOccurrences(of: "\n", with: " ⏎ ")
        NSAttributedString(string: detail, attributes: [.font: Self.detailFont, .paragraphStyle: para,
                                                        .foregroundColor: q.destructive ? NSColor.systemRed : NSColor.white])
            .draw(with: NSRect(x: r.minX, y: 14, width: r.width, height: 15), options: [.usesLineFragmentOrigin])
    }

    @objc private func tapNo() { if let q = request { onDecide?(q, false) } }
    @objc private func tapYes() {
        guard let q = request else { return }
        if canApprove { onDecide?(q, true) } else { onInApp?() }
    }
    @objc private func tapText() { onClose?() }
}

// MARK: - Quick replies to a question

/// Tapping a question's bubble: answer it right from the bar. "Ja, weiter" / "Nein" open that very chat and
/// type the answer; "In App" only opens it. Sessions on another Mac can't be opened by id, so they only get "In App".
final class QuickReplyView: NSView {
    var actor: Actor? { didSet { refresh() } }
    var onReply: ((Actor, String?) -> Void)?   // nil = only open the chat
    var onClose: (() -> Void)?
    private let yes = NSButton(title: "Ja, weiter", target: nil, action: nil)
    private let no = NSButton(title: "Nein", target: nil, action: nil)
    private let app = NSButton(title: "In App", target: nil, action: nil)
    private var shownAt = 0.0
    var expired: Bool { CACurrentMediaTime() - shownAt > 30 }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for (b, sel) in [(yes, #selector(tapYes)), (no, #selector(tapNo)), (app, #selector(tapApp))] {
            b.target = self; b.action = sel
            b.font = .systemFont(ofSize: 13, weight: .medium)
            addSubview(b)
        }
        yes.bezelColor = StageRenderer.askColor
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapText))
        tap.allowedTouchTypes = .direct
        textArea.addGestureRecognizer(tap)
        addSubview(textArea, positioned: .below, relativeTo: yes)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    private let textArea = NSView()
    private var canType: Bool { actor.map { !$0.remote && DesktopApp.chat(forCli: $0.key) != nil } ?? false }

    private func refresh() {
        shownAt = CACurrentMediaTime()
        yes.isHidden = !canType; no.isHidden = !canType
        needsLayout = true; needsDisplay = true
    }

    override func layout() {
        super.layout()
        var x = bounds.maxX
        for b in [app, no, yes] where !b.isHidden {
            let w: CGFloat = b === yes ? 86 : 64
            x -= w + 4
            b.frame = NSRect(x: x, y: 0, width: w, height: 30)
        }
        textArea.frame = NSRect(x: 0, y: 0, width: x, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext, let a = actor else { return }
        StageRenderer.style(a)
        Renderer.draw(c, bounds: NSRect(x: 0, y: 0, width: 46, height: bounds.height),
                      scene: Scene(mood: .waiting, t: CACurrentMediaTime() - shownAt, title: "", subtitle: ""), compact: true)
        StageRenderer.unstyle()
        let head = a.remote ? "\(a.project) · \(a.host) · Rückfrage, antworten in der App" : "\(a.project) · Rückfrage"
        NSAttributedString(string: head, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                      .foregroundColor: NSColor.white])
            .draw(with: NSRect(x: 52, y: 7, width: max(0, textArea.frame.width - 56), height: 17), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    @objc private func tapYes() { if let a = actor { onReply?(a, "Ja, weiter.") } }
    @objc private func tapNo() { if let a = actor { onReply?(a, "Nein.") } }
    @objc private func tapApp() { if let a = actor { onReply?(a, nil) } }
    @objc private func tapText() { onClose?() }
}
