import Foundation
import Testing
@testable import CherryCore

/// CF-360: the chat field grows with long text; Return sends, Shift+Return breaks the line.
@Suite struct ChatComposerTests {
    @Test("CF-360 Return sends and Shift+Return adds a line") func returnKey() {
        #expect(chatReturnKeyAction(shift: false, option: false, command: false, control: false) == .send)
        #expect(chatReturnKeyAction(shift: true, option: false, command: false, control: false) == .newline)
        // Option+Return is left to the field, which already inserts a line break; other chords do nothing here.
        #expect(chatReturnKeyAction(shift: false, option: true, command: false, control: false) == .ignore)
        #expect(chatReturnKeyAction(shift: false, option: false, command: true, control: false) == .ignore)
        #expect(chatReturnKeyAction(shift: true, option: false, command: false, control: true) == .ignore)
    }

    @Test("CF-360 Shift+Return puts the break at the cursor") func newlineAtCursor() {
        let text = "first second"
        let edit = chatInsertingNewline(into: text, utf16Range: 5..<6)
        #expect(edit.text == "first\nsecond")
        #expect(edit.cursor == 6)
    }

    @Test("CF-360 Shift+Return replaces the selected text") func newlineReplacesSelection() {
        let edit = chatInsertingNewline(into: "keep DROP keep", utf16Range: 4..<10)
        #expect(edit.text == "keep\nkeep")
        #expect(edit.cursor == 5)
    }

    @Test("CF-360 Shift+Return with no cursor or a stale one adds the break at the end") func newlineAtEnd() {
        #expect(chatInsertingNewline(into: "abc", utf16Range: nil) == ChatComposerEdit(text: "abc\n", cursor: 4))
        #expect(chatInsertingNewline(into: "abc", utf16Range: 2..<40) == ChatComposerEdit(text: "abc\n", cursor: 4))
    }

    @Test("CF-360 the break never splits an emoji") func newlineKeepsEmojiWhole() {
        // The family emoji spans several UTF-16 units; an offset inside it moves to its end.
        let text = "a👨‍👩‍👧b"
        let edit = chatInsertingNewline(into: text, utf16Range: 2..<2)
        #expect(edit.text == "a👨‍👩‍👧\nb")
    }

    @Test("CF-360 one line keeps the capsule; more lines round the corners less") func shape() {
        #expect(chatComposerMinHeight == 36)
        #expect(chatComposerCornerRadius(height: 36) == 18)
        #expect(chatComposerCornerRadius(height: 36.4) == 18)
        #expect(chatComposerCornerRadius(height: 53) == 12)
        #expect(chatComposerLineLimit == 1...8)
    }

    @Test("CF-360 the field's sizing text counts an empty field and a trailing break as a line") func sizingText() {
        #expect(chatComposerSizingText("") == " ")
        #expect(chatComposerSizingText("one") == "one")
        // A break at the end opens a new line in the editor, so the sizing text must have one too.
        #expect(chatComposerSizingText("one\n") == "one\n ")
        let twenty = (1...20).map { "line \($0)" }.joined(separator: "\n")
        #expect(chatComposerSizingText(twenty) == twenty)
    }
}
