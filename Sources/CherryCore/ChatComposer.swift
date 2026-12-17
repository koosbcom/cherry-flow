import Foundation

// CF-360: the chat field grows with long text. Return sends, Shift+Return breaks the line at the cursor,
// and the field keeps its 36 pt capsule while it holds one line.

/// What Return does in the chat field.
public enum ChatReturnKeyAction: Equatable, Sendable {
    case send
    case newline
    /// Left to the field itself (Option+Return already inserts a break there).
    case ignore
}

/// Return alone sends; Shift+Return adds a line; any other chord is left alone.
public func chatReturnKeyAction(shift: Bool, option: Bool, command: Bool, control: Bool) -> ChatReturnKeyAction {
    if option || command || control { return .ignore }
    return shift ? .newline : .send
}

/// The field's text and cursor (in UTF-16 units) after a line break.
public struct ChatComposerEdit: Equatable, Sendable {
    public var text: String
    public var cursor: Int

    public init(text: String, cursor: Int) {
        self.text = text
        self.cursor = cursor
    }
}

/// Puts a line break in place of the selection. With no selection, or one that no longer fits the text, the break goes at the end.
/// Offsets inside a character move to its edges so an emoji is never split.
public func chatInsertingNewline(into text: String, utf16Range: Range<Int>?) -> ChatComposerEdit {
    let count = text.utf16.count
    guard let range = utf16Range, range.lowerBound >= 0, range.upperBound <= count else {
        return ChatComposerEdit(text: text + "\n", cursor: count + 1)
    }
    // Character edges in UTF-16 units; a cursor inside a character moves to its end, a selection widens to whole characters.
    var edges = [0]
    for character in text { edges.append(edges[edges.count - 1] + character.utf16.count) }
    let up = { (offset: Int) in edges.first { $0 >= offset } ?? count }
    let down = { (offset: Int) in edges.last { $0 <= offset } ?? 0 }
    let startOffset = range.isEmpty ? up(range.lowerBound) : down(range.lowerBound)
    let endOffset = max(startOffset, up(range.upperBound))
    let start = String.Index(utf16Offset: startOffset, in: text)
    let end = String.Index(utf16Offset: endOffset, in: text)
    var result = text
    result.replaceSubrange(start..<end, with: "\n")
    return ChatComposerEdit(text: result, cursor: startOffset + 1)
}

/// The field's height with one line of text, as before CF-360.
public let chatComposerMinHeight: Double = 36

/// Lines shown before the field scrolls inside.
public let chatComposerLineLimit: ClosedRange<Int> = 1...8

/// Half the height (a capsule) while the field holds one line, a gentler corner once it grows.
public func chatComposerCornerRadius(height: Double) -> Double {
    height <= chatComposerMinHeight + 0.5 ? chatComposerMinHeight / 2 : 12
}

/// The text a hidden label lays out to size the field: the draft itself, with a space where the editor shows an empty line
/// (an empty field, or a break at the end), so the label is never shorter than the editor.
public func chatComposerSizingText(_ draft: String) -> String {
    draft.isEmpty || draft.hasSuffix("\n") ? draft + " " : draft
}
