import Foundation
import Network
import Darwin

/// Receives what hooks/tbc-bridge.sh sends: status events from Claude sessions on other Macs, and
/// permission requests (from any Mac, this one included) that wait until you tap Ja / Nein.
/// Listens only on 127.0.0.1 and this Mac's Tailscale address, needs the token from
/// ~/.claude/tbc/header, and accepts other Macs only if their Tailscale IP is in TBC_PEERS.
final class Bridge {
    struct Remote {
        var host: String, session: String, project: String, state: String, tool: String
        var ctx: Int?
        var updated: Double
        var workStart: Double = 0     // when this turn started working (for "working for 3m")
        var parent = ""               // session that started this one (sub-chat), if any
        var bg = 0                    // background tasks still running (the turn may be over)
    }

    final class Request {
        let id = UUID()
        let host: String, session: String, project: String, tool: String, detail: String
        let approvable: Bool, destructive: Bool
        let created = Date().timeIntervalSince1970
        fileprivate var conn: NWConnection?
        init(host: String, session: String, project: String, tool: String, detail: String, approvable: Bool, destructive: Bool) {
            self.host = host; self.session = session; self.project = project; self.tool = tool
            self.detail = detail; self.approvable = approvable; self.destructive = destructive
        }
    }

    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/tbc")
    static var port: UInt16 {
        let p = UserDefaults.standard.integer(forKey: "bridgePort")
        return p > 0 && p < 65536 ? UInt16(p) : 47820
    }

    private(set) var remote: [String: Remote] = [:]      // "host/session"
    private(set) var requests: [Request] = []            // oldest first
    private(set) var subagents: [String: Int] = [:]      // running subagents per session id
    /// Hosts Tailscale reports as offline (lowercased, letters and digits only, e.g. "macmini").
    private(set) var offlineHosts: Set<String> = []

    static func hostKey(_ h: String) -> String { String(h.lowercased().filter { $0.isLetter || $0.isNumber }) }

    func clearSubagents(_ session: String) { subagents[session] = nil }

    /// Asks the Tailscale app which Macs are online (every minute), so a sleeping Mac mini's Claudes turn grey.
    private func checkPeers() {
        let cli = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        guard FileManager.default.isExecutableFile(atPath: cli) else { return }
        DispatchQueue.global(qos: .utility).async {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = ["status", "--json"]
            p.standardOutput = out; p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let peers = o["Peer"] as? [String: [String: Any]] else { return }
            var off = Set<String>()
            for peer in peers.values where (peer["Online"] as? Bool) == false {
                if let h = peer["HostName"] as? String { off.insert(Self.hostKey(h)) }
                if let d = peer["DNSName"] as? String, let first = d.split(separator: ".").first { off.insert(Self.hostKey(String(first))) }
            }
            // A name that is online on another device wins (two Macs once shared a name).
            for peer in peers.values where (peer["Online"] as? Bool) == true {
                if let h = peer["HostName"] as? String { off.remove(Self.hostKey(h)) }
            }
            DispatchQueue.main.async { self.offlineHosts = off }
        }
    }
    var onChange: (() -> Void)?

    private var listeners: [String: NWListener] = [:]    // by local address

    /// What keeps the bridge from working, in words (empty: all fine).
    var problems: [String] {
        var p: [String] = []
        if token.isEmpty { p.append("Kein Token in ~/.claude/tbc/header") }
        if listeners["127.0.0.1"] == nil { p.append("Port \(Self.port) belegt (läuft Touchbar Claude doppelt?)") }
        if !peers.isEmpty {
            if Self.tailscaleIPv4() == nil { p.append("Tailscale ist aus: andere Macs erreichen die Touchbar nicht") }
            else if listeners.count < 2 { p.append("Kein Empfang über Tailscale") }
        }
        return p
    }
    private var token = ""
    private var peers: Set<String> = []
    private var timer: Timer?

    func start() {
        loadConfig()
        rebind()
        // Tailscale may start (or get a new address) after we do: look again now and then.
        timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            self?.loadConfig()
            self?.rebind()
            self?.dropStaleRemotes()
        }
        let peerTimer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.checkPeers() }
        RunLoop.main.add(peerTimer, forMode: .common)
        checkPeers()
        RunLoop.main.add(timer!, forMode: .common)
    }

    // MARK: Config

    private func loadConfig() {
        let header = (try? String(contentsOf: Self.dir.appendingPathComponent("header"), encoding: .utf8)) ?? ""
        token = header.components(separatedBy: "Bearer ").dropFirst().first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cfg = (try? String(contentsOf: Self.dir.appendingPathComponent("config"), encoding: .utf8)) ?? ""
        func value(_ key: String) -> String {
            String(cfg.split(separator: "\n").first { $0.hasPrefix(key + "=") }?.dropFirst(key.count + 1) ?? "")
                .trimmingCharacters(in: .whitespaces)
        }
        peers = Set(value("TBC_PEERS").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        webhook = URL(string: value("TBC_WEBHOOK")).flatMap { $0.scheme == "https" ? $0 : nil }   // never in clear text
        // The secret lives in its own file (like the bridge token), so it never shows up in a config listing.
        let wh = (try? String(contentsOf: Self.dir.appendingPathComponent("webhook-header"), encoding: .utf8)) ?? ""
        webhookSecret = wh.hasPrefix("X-TBC-Secret:") ? wh.dropFirst("X-TBC-Secret:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                                                     : value("TBC_WEBHOOK_SECRET")
    }

    // MARK: Notifications (e.g. n8n -> Telegram)

    private var webhook: URL?
    private var webhookSecret = ""

    /// Tells a webhook (TBC_WEBHOOK in ~/.claude/tbc/config, https only) that a session needs you, has a question
    /// or is done. Only the kind, the chat title and the Mac go out, never command text (it could hold secrets).
    func notify(kind: String, project: String, host: String, minutes: Int? = nil) {
        guard let url = webhook, !webhookSecret.isEmpty else { return }   // no secret, no message
        var body: [String: Any] = ["kind": kind, "project": project, "host": host]
        if let minutes { body["minutes"] = minutes }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !webhookSecret.isEmpty { req.setValue(webhookSecret, forHTTPHeaderField: "X-TBC-Secret") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: Listening

    private func rebind() {
        var addrs = ["127.0.0.1"]
        if let ts = Self.tailscaleIPv4() { addrs.append(ts) }
        for (a, l) in listeners where !addrs.contains(a) { l.cancel(); listeners[a] = nil }
        for a in addrs where listeners[a] == nil {
            let p = NWParameters.tcp
            p.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(a), port: NWEndpoint.Port(rawValue: Self.port)!)
            p.allowLocalEndpointReuse = true
            guard let l = try? NWListener(using: p) else { continue }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self, weak l] s in
                if case .failed = s { l?.cancel(); self?.listeners[a] = nil }   // retried on the next rebind
            }
            l.start(queue: .main)
            listeners[a] = l
        }
    }

    /// This Mac's address in Tailscale's range (100.64.0.0/10), if Tailscale is up.
    static func tailscaleIPv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if a >> 24 == 100, (a >> 16) & 0xC0 == 64 {
                return "\(a >> 24).\((a >> 16) & 0xFF).\((a >> 8) & 0xFF).\(a & 0xFF)"
            }
        }
        return nil
    }

    private func peerAllowed(_ c: NWConnection) -> Bool {
        guard case let .hostPort(host, _) = c.endpoint else { return false }
        let ip = "\(host)".components(separatedBy: "%").first ?? ""
        return ip == "127.0.0.1" || ip == "::1" || peers.contains(ip)
    }

    private func accept(_ c: NWConnection) {
        guard peerAllowed(c) else { c.cancel(); return }
        c.start(queue: .main)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            var b = buf
            if let data { b.append(data) }
            if err != nil || b.count > 256_000 { c.cancel(); return }
            if let req = HTTPRequest(b) { self.handle(req, c) }
            else if done { c.cancel() }
            else { self.read(c, b) }
        }
    }

    // MARK: Requests

    private func handle(_ r: HTTPRequest, _ c: NWConnection) {
        guard !token.isEmpty, r.headers["authorization"] == "Bearer \(token)" else { return respond(c, 401, "") }
        guard r.method == "POST", let obj = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any] else {
            return respond(c, 400, "")
        }
        let s = { (k: String) in (obj[k] as? String) ?? "" }
        switch r.path {
        case "/event":
            let key = s("host") + "/" + s("session")
            // Subagents (from any Mac, this one too): counted per session, the session's own state is untouched.
            if s("state") == "sub+" || s("state") == "sub-" {
                subagents[s("session"), default: 0] += s("state") == "sub+" ? 1 : -1   // never below 0 (see next line)
                if subagents[s("session"), default: 0] <= 0 { subagents[s("session")] = nil }
                respond(c, 200, "ok"); onChange?(); return
            }
            if ["done", "idle", "end"].contains(s("state")) { subagents[s("session")] = nil }
            if s("state") == "end" {
                remote[key] = nil
            } else {
                let now = Date().timeIntervalSince1970
                let prev = remote[key]
                let busy = { (st: String?) in st == "working" || st == "waiting" }
                var r = Remote(host: s("host"), session: s("session"), project: s("project").isEmpty ? (prev?.project ?? "") : s("project"), state: s("state"),
                               tool: s("tool"), ctx: (obj["ctx"] as? Int) ?? prev?.ctx, updated: now)
                r.workStart = busy(prev?.state) ? (prev?.workStart ?? now) : now
                r.parent = s("parent").isEmpty ? (prev?.parent ?? "") : s("parent")
                r.bg = (obj["bg"] as? Int) ?? prev?.bg ?? 0
                remote[key] = r
            }
            // Only a finished turn releases a request: tool calls of subagents or parallel tools
            // of the same session would otherwise drop it. (Answered in the app: the hook hangs up.)
            if ["done", "idle", "end", "asking"].contains(s("state")) { sessionMovedOn(s("session")) }
            respond(c, 200, "ok")
            onChange?()
        case "/permission":
            let q = Request(host: s("host"), session: s("session"), project: s("project"), tool: s("tool"), detail: s("detail"),
                            approvable: obj["approvable"] as? Bool ?? false, destructive: obj["destructive"] as? Bool ?? true)
            q.conn = c
            requests.append(q)
            watchClose(q, c)
            onChange?()
        default:
            respond(c, 404, "")
        }
    }

    /// The hook gave up (its timeout) or was stopped: forget the request.
    private func watchClose(_ q: Request, _ c: NWConnection) {
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .cancelled, .failed: self?.remove(q)
            default: break
            }
        }
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, done, err in
            if done || err != nil { c.cancel(); self?.remove(q) }
        }
    }

    /// Answer a request from the bar. `allow` only counts if the hook also found it approvable.
    func decide(_ q: Request, allow: Bool) {
        guard let c = q.conn else { return }
        q.conn = nil
        respond(c, 200, allow && q.approvable ? "allow" : "deny")
        remove(q)
    }

    /// Something happened in that session after the request (answered in the Claude app, or it went
    /// on): release the waiting hook without a decision and drop the badge.
    func sessionMovedOn(_ session: String, at time: Double = Date().timeIntervalSince1970) {
        for q in requests where q.session == session && time - q.created > 1 {
            if let c = q.conn { q.conn = nil; respond(c, 200, "") }
            remove(q)
        }
    }

    private func remove(_ q: Request) {
        guard let i = requests.firstIndex(where: { $0 === q }) else { return }
        requests.remove(at: i)
        // The hook went away without an answer from the bar (dialog answered, Esc, denied: Claude ends
        // the hook then, with no event after it). The session isn't waiting for a permission any more.
        if q.conn != nil { abandoned[q.session] = Date().timeIntervalSince1970 }
        onChange?()
    }

    /// When a session's permission request ended without an answer from the bar.
    private(set) var abandoned: [String: Double] = [:]

    private func dropStaleRemotes() {
        let now = Date().timeIntervalSince1970
        remote = remote.filter { now - $0.value.updated < 12 * 3600 }
    }

    private func respond(_ c: NWConnection, _ code: Int, _ body: String) {
        let b = Data(body.utf8)
        let head = "HTTP/1.1 \(code) \(code == 200 ? "OK" : "Error")\r\nContent-Length: \(b.count)\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + b, completion: .contentProcessed { _ in c.cancel() })
    }
}

/// Just enough HTTP/1.1 for curl: request line, headers, Content-Length body. nil = not complete yet.
struct HTTPRequest {
    let method: String, path: String
    let headers: [String: String]
    let body: Data

    init?(_ data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var h: [String: String] = [:]
        for l in lines.dropFirst() {
            guard let i = l.firstIndex(of: ":") else { continue }
            h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        let len = Int(h["content-length"] ?? "0") ?? 0
        let rest = data[end.upperBound...]
        guard rest.count >= len else { return nil }
        method = String(first[0]); path = String(first[1]); headers = h; body = Data(rest.prefix(len))
    }
}
