import Cocoa

// MARK: - The Claude desktop app's own files (read only)
//
// ~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/local_<id>.json
//   one record per chat in the Code tab: its title, model and the Claude Code session id it runs.
// ~/Library/Application Support/Claude/plan-usage-history.json
//   plan usage the app saw ({"samples": [{"t": ms, "u": {"fh": 5-hour %, "sd": weekly %}}]}).
// claude://code/continue?session=local_<id> opens that chat in the app.

enum DesktopApp {
    struct Chat { var localId: String; var title: String; var model: String; var archived: Bool }

    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude")
    private static var byCli: [String: Chat] = [:]
    private static var parsed: [String: (Date, [String], Chat)] = [:]   // file -> (mtime, cli ids, chat)
    private static var lastScan = -1e9

    /// The desktop chat running this Claude Code session, if it is one.
    static func chat(forCli id: String) -> Chat? {
        scanIfNeeded()
        return byCli[id]
    }

    private static func scanIfNeeded() {
        let now = CACurrentMediaTime()
        guard now - lastScan > 3 else { return }
        lastScan = now
        let fm = FileManager.default
        let root = support.appendingPathComponent("claude-code-sessions")
        var seen = Set<String>()
        for a in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            for o in (try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(a).path)) ?? [] {
                let dir = root.appendingPathComponent(a).appendingPathComponent(o)
                for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("local_") && f.hasSuffix(".json") {
                    let path = dir.appendingPathComponent(f).path
                    seen.insert(path)
                    guard let m = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { continue }
                    if let p = parsed[path], p.0 == m { continue }
                    guard let data = fm.contents(atPath: path),
                          let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let local = j["sessionId"] as? String else { continue }
                    let ids = ["cliSessionId", "lastAssistantCliSessionId"].compactMap { j[$0] as? String }.filter { !$0.isEmpty }
                    let chat = Chat(localId: local, title: j["title"] as? String ?? "",
                                    model: j["model"] as? String ?? "", archived: j["isArchived"] as? Bool ?? false)
                    parsed[path] = (m, ids, chat)
                }
            }
        }
        parsed = parsed.filter { seen.contains($0.key) }
        var map: [String: Chat] = [:]
        for (_, ids, chat) in parsed.values { for id in ids { map[id] = chat } }
        byCli = map
    }

    /// Opens that chat in the Claude app.
    static func open(_ chat: Chat) {
        guard let url = URL(string: "claude://code/continue?session=\(chat.localId)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// The newest plan usage sample the Claude app saved (it saves one at most every few minutes,
    /// whenever it checks your usage). No reset times are stored there.
    static func planUsage() -> AccountUsage? {
        let url = support.appendingPathComponent("plan-usage-history.json")
        guard let data = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let samples = j["samples"] as? [[String: Any]], let last = samples.last,
              let t = (last["t"] as? NSNumber)?.doubleValue, let u = last["u"] as? [String: Any] else { return nil }
        var a = AccountUsage(at: Date(timeIntervalSince1970: t / 1000))
        a.fiveHour = (u["fh"] as? NSNumber)?.doubleValue
        a.week = (u["sd"] as? NSNumber)?.doubleValue
        a.fromDesktop = true
        return (a.fiveHour == nil && a.week == nil) ? nil : a
    }

    /// Context window when no status line reported one. Override with
    /// `defaults write com.touchbarclaude.app contextLimit -int 1000000`.
    static func defaultContextLimit(model: String, tokens: Int) -> Int {
        let set = UserDefaults.standard.integer(forKey: "contextLimit")
        if set > 0 { return max(set, tokens) }
        let base = model.lowercased()
        let guess = base.contains("haiku") && !base.contains("[1m]") ? 200_000 : 1_000_000
        return tokens > guess ? 1_000_000 : guess
    }
}

// MARK: - Yes / No at the right of the status page while Claude asks for permission

enum QuickGauges {
    static let width: CGFloat = 92
    static func color(_ pct: Double) -> NSColor {
        pct >= 0.9 ? NSColor(srgbRed: 1, green: 0.36, blue: 0.33, alpha: 1)
            : pct >= 0.7 ? NSColor(srgbRed: 1, green: 0.78, blue: 0.27, alpha: 1)
            : NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)   // Claude clay
    }

    /// While Claude asks for permission: "Yes" (Return) and "No" (Esc) in the gauges' place.
    static func drawAnswerButtons(_ c: CGContext, bounds: CGRect) {
        let x = bounds.maxX - width
        let w = (width - 4) / 2, h = bounds.height - 4
        let font = NSFont.systemFont(ofSize: 12, weight: .bold)
        for (i, (label, color)) in [("✓ Yes", NSColor(srgbRed: 0.30, green: 0.68, blue: 0.36, alpha: 1)),
                                    ("✕ No", NSColor(srgbRed: 0.80, green: 0.30, blue: 0.27, alpha: 1))].enumerated() {
            let r = CGRect(x: x + CGFloat(i) * (w + 4), y: bounds.minY + 2, width: w, height: h)
            color.setFill()
            NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
            let s = NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: NSColor.white])
            let sz = s.size()
            s.draw(at: NSPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2))
        }
    }
}

// MARK: - Sessions page: one button per active session; tap to jump to it

struct SessionEntry: Equatable {
    var id: String
    var state: String
    var title: String
    var contextPct: Double?
    var desktopLocalId: String?
}

final class SessionsPage: NSView, NSScrubberDataSource, NSScrubberFlowLayoutDelegate {
    private let scrubber = NSScrubber()
    private(set) var entries: [SessionEntry] = []
    var onPick: ((SessionEntry) -> Void)?
    private let empty = NSTextField(labelWithString: "No Claude sessions running")
    private static let itemId = NSUserInterfaceItemIdentifier("session")

    override init(frame: NSRect) {
        super.init(frame: frame)
        scrubber.translatesAutoresizingMaskIntoConstraints = false
        scrubber.dataSource = self
        scrubber.delegate = self
        scrubber.mode = .free
        scrubber.isContinuous = false
        scrubber.selectionBackgroundStyle = .roundedBackground
        scrubber.showsAdditionalContentIndicators = true
        let layout = NSScrubberFlowLayout()
        layout.itemSpacing = 6
        scrubber.scrubberLayout = layout
        scrubber.register(SessionItemView.self, forItemIdentifier: Self.itemId)
        addSubview(scrubber)
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.font = .systemFont(ofSize: 12)
        empty.textColor = NSColor(white: 1, alpha: 0.55)
        addSubview(empty)
        NSLayoutConstraint.activate([
            scrubber.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrubber.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrubber.topAnchor.constraint(equalTo: topAnchor),
            scrubber.bottomAnchor.constraint(equalTo: bottomAnchor),
            empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            empty.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func setEntries(_ list: [SessionEntry]) {
        empty.isHidden = !list.isEmpty
        guard list != entries else { return }
        let sameIds = list.map(\.id) == entries.map(\.id)
        entries = list
        if sameIds {
            for i in entries.indices { (scrubber.itemViewForItem(at: i) as? SessionItemView)?.entry = entries[i] }
        } else {
            scrubber.reloadData()
        }
    }

    func numberOfItems(for scrubber: NSScrubber) -> Int { entries.count }

    func scrubber(_ scrubber: NSScrubber, viewForItemAt index: Int) -> NSScrubberItemView {
        let v = scrubber.makeItem(withIdentifier: Self.itemId, owner: nil) as? SessionItemView ?? SessionItemView()
        v.entry = entries[index]
        return v
    }

    func scrubber(_ scrubber: NSScrubber, layout: NSScrubberFlowLayout, sizeForItemAt index: Int) -> NSSize {
        NSSize(width: ceil(SessionItemView.width(of: entries[index])), height: 30)
    }

    func scrubber(_ scrubber: NSScrubber, didSelectItemAt index: Int) {
        guard entries.indices.contains(index) else { return }
        onPick?(entries[index])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { scrubber.selectedIndex = -1 }
    }
}

final class SessionItemView: NSScrubberItemView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }   // clickable in the island
    var entry: SessionEntry? { didSet { needsDisplay = true } }
    private static let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    private static let pctFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
    private static let maxTitle: CGFloat = 150

    static func title(_ e: SessionEntry) -> String { e.title.isEmpty ? "Session" : e.title }

    static func width(of e: SessionEntry) -> CGFloat {
        let t = min(maxTitle, NSAttributedString(string: title(e), attributes: [.font: font]).size().width)
        let p = e.contextPct.map { NSAttributedString(string: "\(Int($0.rounded()))%", attributes: [.font: pctFont]).size().width + 8 } ?? 0
        return 10 + 8 + 7 + t + p + 10
    }

    static func dotColor(_ state: String) -> NSColor {
        switch state {
        case "waiting": return NSColor(srgbRed: 1, green: 0.62, blue: 0.2, alpha: 1)
        case "working": return NSColor(srgbRed: 0.35, green: 0.85, blue: 0.45, alpha: 1)
        case "done": return NSColor(srgbRed: 0.44, green: 0.72, blue: 0.91, alpha: 1)
        default: return NSColor(white: 1, alpha: 0.4)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let e = entry else { return }
        let box = bounds
        (e.state == "waiting" ? NSColor(srgbRed: 1, green: 0.62, blue: 0.2, alpha: 0.28) : NSColor(white: 1, alpha: 0.14)).setFill()
        NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
        Self.dotColor(e.state).setFill()
        NSBezierPath(ovalIn: NSRect(x: box.minX + 10, y: box.midY - 4, width: 8, height: 8)).fill()
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let t = NSAttributedString(string: Self.title(e), attributes: [.font: Self.font, .foregroundColor: NSColor.white, .paragraphStyle: para])
        let tw = min(Self.maxTitle, t.size().width)
        let th = t.size().height
        t.draw(with: NSRect(x: box.minX + 25, y: box.midY - th / 2, width: tw, height: th), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if let pct = e.contextPct {
            let s = NSAttributedString(string: "\(Int(pct.rounded()))%", attributes: [.font: Self.pctFont, .foregroundColor: QuickGauges.color(pct / 100)])
            s.draw(at: NSPoint(x: box.minX + 25 + tw + 8, y: box.midY - s.size().height / 2))
        }
    }
}
