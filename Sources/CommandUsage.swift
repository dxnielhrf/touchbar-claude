import Foundation

/// How often you used each slash command: counted from Claude Code transcripts
/// (`<command-name>/x</command-name>`, written for the app and the terminal alike) plus taps on the bar.
/// Scanned in the background at most every 10 minutes; reads only the last 2 MB of the newest 200 transcripts.
enum CommandUsage {
    private static var cache: [String: Int] = [:]
    private static var scannedAt = 0.0
    private static var scanning = false
    private static let tapsKey = "commandTaps"

    static func counts() -> [String: Int] {
        let now = Date().timeIntervalSince1970
        if !scanning, now - scannedAt > 600 {
            scanning = true
            DispatchQueue.global(qos: .utility).async {
                let c = scan()
                DispatchQueue.main.async { cache = c; scannedAt = Date().timeIntervalSince1970; scanning = false }
            }
        }
        var out = cache
        for (k, v) in (UserDefaults.standard.dictionary(forKey: tapsKey) as? [String: Int]) ?? [:] { out[k, default: 0] += v }
        return out
    }

    static func tapped(_ name: String) {
        var d = (UserDefaults.standard.dictionary(forKey: tapsKey) as? [String: Int]) ?? [:]
        d[name, default: 0] += 1
        UserDefaults.standard.set(d, forKey: tapsKey)
    }

    private static func scan() -> [String: Int] {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        var files: [(URL, Date)] = []
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] where f.pathExtension == "jsonl" {
                files.append((f, (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast))
            }
        }
        var out: [String: Int] = [:]
        let marker = Data("<command-name>/".utf8)
        for (f, _) in files.sorted(by: { $0.1 > $1.1 }).prefix(200) {
            guard let h = try? FileHandle(forReadingFrom: f) else { continue }
            let size = (try? h.seekToEnd()) ?? 0
            try? h.seek(toOffset: size > 2_000_000 ? size - 2_000_000 : 0)
            let data = h.readDataToEndOfFile(); try? h.close()
            var from = data.startIndex
            while let r = data.range(of: marker, in: from..<data.endIndex) {
                var end = r.upperBound
                while end < data.endIndex, end - r.upperBound < 80, data[end] != UInt8(ascii: "<") { end += 1 }
                if let name = String(data: data[r.upperBound..<end], encoding: .utf8), !name.isEmpty { out[name, default: 0] += 1 }
                from = end
            }
        }
        return out
    }
}
