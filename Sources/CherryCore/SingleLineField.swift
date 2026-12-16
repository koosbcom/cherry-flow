import Foundation

/// CF-343: a text field that wraps on screen still holds one line. A typed or pasted line break, with the spaces
/// around it, becomes `joiner`: a space for a name, nothing for a link (a link pasted across lines is one address).
/// The saved value never carries a newline.
public func oneLineField(_ text: String, joiner: String = " ") -> String {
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
            if pendingBreak && !out.isEmpty { out.append(joiner) }
            pendingBreak = false
            out.append(ch)
        }
    }
    return out
}

/// CF-343 F1: the saved form of a link. What the user types or pastes has its breaks removed as they type
/// (`oneLineField(_, joiner: "")`); a break still there at save time came with a link already saved, and is kept as the
/// `%0A` the address was read with, so saving the form never changes where that link goes. A link that is no address at
/// all is joined like a typed one. Either way the result holds no line break.
public func oneLineLink(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.contains(where: \.isNewline) else { return trimmed }
    if let url = webAddress(trimmed), !url.absoluteString.contains(where: \.isNewline) { return url.absoluteString }
    return oneLineField(trimmed, joiner: "")
}
