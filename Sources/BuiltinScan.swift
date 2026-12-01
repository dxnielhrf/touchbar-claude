import Foundation

/// The built-in slash commands of the installed Claude Code, read once per version from its binary
/// (`type:"local",name:"goal"` and similar) and cached in ~/.claude/tbc/builtins-<version>.txt.
/// New commands (like /goal) then show up without updating this app.
enum BuiltinScan {
    private static var cached: [String]?
    private static var scanning = false

    static func names() -> [String] {
        if let c = cached { return c }
        let fm = FileManager.default
        let versions = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/claude/versions")
        guard let latest = (try? fm.contentsOfDirectory(atPath: versions.path))?
                .sorted(by: { $0.compare($1, options: .numeric) == .orderedAscending }).last else { return [] }
        let cache = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/tbc/builtins-\(latest).txt")
        if let s = try? String(contentsOf: cache, encoding: .utf8) {
            cached = s.split(separator: "\n").map(String.init)
            return cached!
        }
        guard !scanning else { return [] }
        scanning = true
        let bin = versions.appendingPathComponent(latest).path
        DispatchQueue.global(qos: .utility).async {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "/usr/bin/strings -n 4 \"$1\" | /usr/bin/grep -oE 'type:\"(local|local-jsx|prompt)\",name:\"[a-z][a-z0-9-]{1,30}\"' | /usr/bin/sed -E 's/.*name:\"//; s/\"//' | /usr/bin/sort -u", "sh", bin]
            p.standardOutput = out; p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let list = (String(data: data, encoding: .utf8) ?? "").split(separator: "\n").map(String.init)
            if list.count > 20 { try? list.joined(separator: "\n").write(to: cache, atomically: true, encoding: .utf8) }
            DispatchQueue.main.async { cached = list; scanning = false }
        }
        return []
    }
}
