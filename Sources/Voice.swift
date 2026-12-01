import Cocoa

/// The microphone key on the bar: brings the Claude app forward and presses its voice shortcut,
/// so you dictate into Claude's own input and see the text appear live. Tap again to stop.
/// Uses Claude's "Diktat-Tastenkombination" (Settings → General), default ⌘D;
/// change with `defaults write com.touchbarclaude.app voiceKeyCode -int <code>` and
/// `defaults write com.touchbarclaude.app voiceMods -string "cmd"` (ctrl, alt, shift, cmd).
enum Dictation {
    static var keyCode: CGKeyCode {
        let k = UserDefaults.standard.integer(forKey: "voiceKeyCode")
        return k > 0 ? CGKeyCode(k) : 2   // 2 = D
    }

    static var flags: CGEventFlags {
        let s = UserDefaults.standard.string(forKey: "voiceMods") ?? "cmd"
        var f: CGEventFlags = []
        for m in s.lowercased().split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch m {
            case "ctrl", "control": f.insert(.maskControl)
            case "alt", "option", "opt": f.insert(.maskAlternate)
            case "shift": f.insert(.maskShift)
            case "cmd", "command": f.insert(.maskCommand)
            default: break
            }
        }
        return f
    }

    /// Posts the shortcut once (needs the Accessibility permission, like typing slash commands).
    static func pressShortcut() {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: down) else { continue }
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    static func micImage(on: Bool) -> NSImage? {
        NSImage(systemSymbolName: on ? "mic.fill" : "mic", accessibilityDescription: on ? "Diktat beenden" : "Diktieren")
    }
}

/// ⌘D only works while Claude's chat input has the text cursor. Put it there through the
/// Accessibility API: find the message box (the lowest text area in the front window) and focus it.
enum ComposerFocus {
    static let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/tbc/dictation.log")

    static func note(_ s: String) {
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: log) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: log, atomically: true, encoding: .utf8) }
    }

    private static func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    private static func frame(_ e: AXUIElement) -> CGRect {
        var p = CGPoint.zero, s = CGSize.zero
        if let v = attr(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
        if let v = attr(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
        return CGRect(origin: p, size: s)
    }

    /// Claude's usage pop-up next to the input, e.g. "Nutzung: 12 % des 5-Stunden-Limits, Wird um 19:10 zurückgesetzt".
    static var lastUsage: String?


    /// Is Claude dictating right now? (its mic says "Diktat stoppen" / "Stop dictation" while it is)
    static func isDictating(_ mic: AXUIElement) -> Bool {
        let t = text(mic).lowercased()
        return t.contains("stopp") || t.contains("stop")
    }

    /// What is in the text field that has the cursor in `pid`'s app (nil: not a text field).
    static func typedText(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        guard let f = attr(app, kAXFocusedUIElementAttribute) else { return nil }
        let e = f as! AXUIElement
        let role = attr(e, kAXRoleAttribute) as? String ?? ""
        guard role == kAXTextAreaRole || role == kAXTextFieldRole else { return nil }
        return attr(e, kAXValueAttribute) as? String
    }

    static func text(_ e: AXUIElement) -> String {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, "AXIdentifier"]
            .compactMap { attr(e, $0) as? String }.filter { !$0.isEmpty }.joined(separator: " | ")
    }

    /// Claude's own microphone button next to the chat input. Pressing it (rather than ⌘D) starts
    /// dictation the same way a click does, so it keeps going when you switch to another app.
    static func micButton(pid: pid_t, quiet: Bool = false) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let win = attr(app, kAXFocusedWindowAttribute) ?? attr(app, kAXMainWindowAttribute) else { return nil }
        var queue: [(AXUIElement, Int)] = [(win as! AXUIElement, 0)]
        var buttons: [(AXUIElement, String, CGRect)] = []
        var field: CGRect?
        var seen = 0
        while !queue.isEmpty, seen < 5000 {
            let (e, depth) = queue.removeFirst(); seen += 1
            let role = attr(e, kAXRoleAttribute) as? String ?? ""
            // Electron draws some icon buttons as groups/images that still take a press: collect anything small.
            if role != kAXTextAreaRole, role != kAXStaticTextRole, role != kAXWindowRole {
                let fr = frame(e)
                if fr.width > 4, fr.width < 60, fr.height > 4, fr.height < 60 {
                    buttons.append((e, "\(role) " + text(e), fr))
                }
            }
            if role == kAXTextAreaRole, frame(e).width > 150, field == nil || frame(e).maxY > field!.maxY { field = frame(e) }
            if depth < 40, let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] { queue += kids.map { ($0, depth + 1) } }
        }
        // Only the input's own toolbar counts: other buttons in the window (chat messages, reply buttons)
        // can contain the same words, and pressing one of those would do something else entirely.
        guard let f = field else { if !quiet { note("no input field") }; return nil }
        let box = f.insetBy(dx: -60, dy: -110)
        let near = buttons.filter { box.intersects($0.2) && $0.2.width < 60 && $0.2.height < 60 }
        if !quiet { note("input at \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)); near: " + near.map { "[\($0.1) @\(Int($0.2.minX)),\(Int($0.2.minY))]" }.joined(separator: " ")) }
        // Claude's mic is a checkbox: "Zum Aufnehmen gedrückt halten" / "Diktat stoppen" (German UI).
        let words = ["aufnehmen", "diktat", "dictat", "record", "voice", "mikrofon", "microphone"]
        let pick = near.first { b in
            let t = b.1.lowercased()
            return t.hasPrefix("axcheckbox") && words.contains { t.contains($0) }
        } ?? near.first { b in
            let t = b.1.lowercased()
            return t.hasPrefix("axbutton") && words.contains { t.contains($0) } && t.count < 50
        }
        lastUsage = buttons.first { $0.1.contains("Limit") || $0.1.lowercased().contains("usage") }?.1
        if let p = pick, !quiet { note("mic: [\(p.1)]") }
        return pick?.0
    }

    /// true if the chat input now has focus.
    @discardableResult
    static func focus(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        // Electron apps only build their accessibility tree when asked.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let win = attr(app, kAXFocusedWindowAttribute) ?? attr(app, kAXMainWindowAttribute) else {
            note("no window (accessibility allowed: \(AXIsProcessTrusted()))"); return false
        }
        var best: (AXUIElement, CGRect)?
        var queue: [(AXUIElement, Int)] = [(win as! AXUIElement, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 4000 {
            let (e, depth) = queue.removeFirst(); seen += 1
            let role = attr(e, kAXRoleAttribute) as? String ?? ""
            if role == kAXTextAreaRole || role == kAXTextFieldRole || role == "AXComboBox" {
                let f = frame(e)
                if f.width > 150, f.height > 10, best == nil || f.maxY > best!.1.maxY { best = (e, f) }
            }
            if depth < 40, let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] { queue += kids.map { ($0, depth + 1) } }
        }
        guard let (field, f) = best else { note("no text area found in \(seen) elements"); return false }
        let r = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        note("focus text area at \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)): \(r.rawValue)")
        return r == .success
    }
}
