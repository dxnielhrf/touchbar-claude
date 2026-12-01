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
