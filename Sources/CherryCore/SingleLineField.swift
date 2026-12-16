import Foundation

/// CF-343: a text field that wraps on screen still holds one line. A typed or pasted line break becomes a
/// space, and a run of breaks with the spaces around them becomes one space, so the saved value never
/// carries a newline.
public func oneLineField(_ text: String) -> String {
    guard text.contains(where: \.isNewline) else { return text }
    var out = ""
    var pendingBreak = false
    for ch in text {
        if ch.isNewline {
            while out.last == " " || out.last == "\t" { out.removeLast() }
            pendingBreak = true
        } else if pendingBreak && (ch == " " || ch == "\t") {
            continue
        } else {
            if pendingBreak && !out.isEmpty { out.append(" ") }
            pendingBreak = false
            out.append(ch)
        }
    }
    return out
}
