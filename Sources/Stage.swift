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
    var pending: [Bridge.Request] = []
    var needsYou: Bool { !pending.isEmpty || state == "waiting" }
}

extension StatusModel {
    /// A session nobody touched for this long leaves the bar (it comes back with its next prompt).
    static let idleHide: Double = 20 * 60
    static let localHost: String = ProcessInfo.processInfo.hostName.components(separatedBy: ".").first ?? "Mac"

    /// Every live session, most urgent first: open requests (oldest first), waiting, working, the rest.
    var actors: [Actor] {
        let now = Date().timeIntervalSince1970
        var out: [Actor] = sessions.compactMap { s in
            if s.state == "working", now - s.updated > Self.staleWorking { return nil }
            if s.state != "working", now - s.updated > Self.idleHide { return nil }   // finished and left alone
            let m = meta(s.id)
            let project = m.count > 4 && !m[4].isEmpty ? m[4] : (m.count > 1 ? (m[1] as NSString).lastPathComponent : "Claude")
            return Actor(key: s.id, host: Self.localHost, project: project, state: s.state, updated: s.updated, remote: false,
                         workStart: s.state == "done" ? s.since : s.workStart, tool: s.tool)
        }
        for r in bridge.remote.values {
            if r.state == "working", now - r.updated > Self.staleWorking { continue }
            if r.state != "working", now - r.updated > Self.idleHide { continue }
            out.append(Actor(key: r.session, host: r.host, project: r.project, state: r.state, updated: r.updated,
                             remote: r.host != Self.localHost, ctx: r.ctx,
                             workStart: r.state == "done" ? r.updated : r.workStart, tool: r.tool))
        }
        for q in bridge.requests {
            if let i = out.firstIndex(where: { $0.key == q.session }) {
                out[i].pending.append(q)
            } else {   // a request from a session we have no status for yet
                out.append(Actor(key: q.session, host: q.host, project: q.project, state: "waiting", updated: q.created,
                                 remote: q.host != Self.localHost, pending: [q]))
            }
        }
        func rank(_ a: Actor) -> Int {
            if !a.pending.isEmpty { return 0 }
            switch a.state { case "waiting": return 1; case "working": return 2; case "done": return 3; default: return 4 }
        }
        return out.sorted {
            let (r0, r1) = (rank($0), rank($1))
            if r0 != r1 { return r0 < r1 }
            if r0 == 0 { return $0.pending[0].created < $1.pending[0].created }
            return $0.updated > $1.updated
        }
    }

    var anyoneNeedsYou: Bool { !bridge.requests.isEmpty || actors.contains { $0.needsYou } }
}

// MARK: - Drawing the stage

enum StageRenderer {
    static let itemW: CGFloat = 28
    static let paper = NSColor(srgbRed: 0xF4 / 255, green: 0xF1 / 255, blue: 0xEA / 255, alpha: 1)
    static let ink = NSColor(srgbRed: 0x2A / 255, green: 0x1B / 255, blue: 0x16 / 255, alpha: 1)
    static let badge = NSColor(srgbRed: 0xE2 / 255, green: 0x4B / 255, blue: 0x4A / 255, alpha: 1)

    static func tint(_ a: Actor) -> CGColor { a.remote ? Renderer.remoteTint : Renderer.localTint }

    /// Each chat gets its own hat colour (stable for the session), so you can tell them apart.
    static let hats: [CGColor] = [0x8BD17C, 0xF2C14E, 0xE86FA8, 0x9B8CE8, 0x4FC3B0, 0xF4F1EA].map {
        CGColor(srgbRed: CGFloat(($0 >> 16) & 0xFF) / 255, green: CGFloat(($0 >> 8) & 0xFF) / 255, blue: CGFloat($0 & 0xFF) / 255, alpha: 1)
    }
    static func hat(_ a: Actor) -> CGColor {
        var h: UInt32 = 5381
        for b in a.key.utf8 { h = (h &* 33) &+ UInt32(b) }   // djb2: same colour on every launch
        return hats[Int(h % UInt32(hats.count))]
    }
    static func style(_ a: Actor) { Renderer.tint = tint(a); Renderer.hat = hat(a) }
    static func unstyle() { Renderer.tint = Renderer.localTint; Renderer.hat = nil }

    /// Who stands big: the one you just tapped (for 20 s), else whoever needs you, else your last pick,
    /// else the most recently active.
    static func focus(_ acts: [Actor], selected: String?, selectedAt: Double) -> Actor? {
        let picked = acts.first { $0.key == selected }
        if let p = picked, CACurrentMediaTime() - selectedAt < 20 { return p }
        return acts.first { $0.needsYou } ?? picked ?? acts.first
    }

    /// The queue: whoever needs you first, the rest in a fixed order so they don't jump around.
    static func queueOrder(_ acts: [Actor]) -> [Actor] {
        acts.sorted {
            if $0.needsYou != $1.needsYou { return $0.needsYou }
            return ($0.host, $0.project, $0.key) < ($1.host, $1.project, $1.key)
        }
    }

    static func statusScene(_ a: Actor, model: StatusModel, t: Double) -> Scene {
        let now = Date().timeIntervalSince1970
        var title = a.project
        if a.remote { title += " · \(a.host)" }
        var parts: [String] = []
        switch a.state == "done" ? .done : mood(a) {
        case .working:
            parts.append(StatusModel.label(for: a.tool))
            if a.workStart > 0 { parts.append(StatusModel.duration(now - a.workStart)) }
        case .done:
            parts.append(a.workStart > 0 ? "fertig vor \(StatusModel.duration(now - a.workStart))" : "fertig")
        default:
            parts.append("bereit")
        }
        var ctx = a.ctx
        if ctx == nil, !a.remote {
            let m = model.meta(a.key)
            if let path = m.first, !path.isEmpty { ctx = model.reader.details(transcript: path)?.contextTokens }
        }
        if let k = ctx, k > 0 { parts.append("Kontext \(k >= 1000 ? "\(k / 1000)k" : "\(k)")") }
        return Scene(mood: mood(a), t: t, title: title, subtitle: parts.joined(separator: " · "))
    }

    static func statusWidth(_ s: Scene) -> CGFloat {
        NSAttributedString(string: s.title, attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold)]).size().width
            + NSAttributedString(string: s.subtitle, attributes: [.font: NSFont.systemFont(ofSize: 12)]).size().width + 20
    }

    static func mood(_ a: Actor) -> Mood {
        if a.needsYou { return .waiting }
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
        if n == 1 { return "\(a.project)\(where_(a)) braucht eine Freigabe · tippen" }
        if n > 1 { return "\(a.project)\(where_(a)) hat \(n) Freigaben · tippen" }
        if a.remote { return "\(a.project)\(where_(a)) braucht dich" }
        return "\(a.project) braucht dich · tippen öffnet Claude"
    }

    /// Width the queue needs for `n` Claudes when it may use up to `maxW`.
    static func queueWidth(_ n: Int, maxW: CGFloat) -> CGFloat {
        guard n > 0 else { return 0 }
        let fit = max(1, Int(maxW / itemW))
        return n > fit ? CGFloat(fit - 1) * itemW + 30 : CGFloat(n) * itemW
    }

    /// The queue, left to right from `x0` (right after the bubble or status text). Records where
    /// each Claude is, for taps.
    static func drawQueue(_ c: CGContext, x0: CGFloat, maxW: CGFloat, height: CGFloat, others: [Actor], t: Double, hits: inout [(CGRect, String)]) {
        guard !others.isEmpty else { return }
        let fit = max(1, Int(maxW / itemW))
        let shown = others.prefix(others.count > fit ? fit - 1 : fit)
        let more = others.count - shown.count
        var x = x0
        for a in shown {
            // Wider than the body: the "?" and the arms reach out to the right and must not be clipped.
            let r = CGRect(x: x, y: 7, width: itemW - 2, height: 18)
            style(a)
            let m = mood(a)
            // Small ones show what they do (hammer while working), so you see at a glance who is busy.
            Renderer.draw(c, bounds: r, scene: Scene(mood: m == .done ? .idle : m, t: t, title: "", subtitle: ""), compact: true)
            unstyle()
            if !a.pending.isEmpty { drawBadge("\(a.pending.count)", at: CGPoint(x: r.maxX - 2, y: 6)) }
            else if a.needsYou { drawBadge("!", at: CGPoint(x: r.maxX - 2, y: 6)) }
            hits.append((CGRect(x: x, y: 0, width: itemW, height: height), a.key))
            x += itemW
        }
        if more > 0 {
            let s = NSAttributedString(string: "+\(more)", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 1, alpha: 0.6)])
            s.draw(at: NSPoint(x: x + 3, y: (height - s.size().height) / 2))
        }
    }

    static func drawBadge(_ text: String, at p: CGPoint) {
        let r = NSRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)
        badge.setFill()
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
        drawBubble(bounds: NSRect(x: bounds.minX + 50, y: 4, width: w, height: 22), text: text, mono: false)
        return bounds.minX + 50 + w
    }

    static func drawBubble(bounds r: NSRect, text: String, mono: Bool) {
        guard r.width > 30 else { return }
        paper.setFill()
        NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11).fill()
        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: r.minX + 2, y: r.midY - 4))
        tail.line(to: NSPoint(x: r.minX - 5, y: r.midY + 1))
        tail.line(to: NSPoint(x: r.minX + 4, y: r.midY + 3))
        tail.fill()
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let font = mono ? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) : NSFont.systemFont(ofSize: 12)
        let s = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: para])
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
