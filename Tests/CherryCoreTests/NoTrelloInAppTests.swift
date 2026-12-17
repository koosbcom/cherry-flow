import Foundation
import Testing

// CF-384: the app reads and answers only through CherryAgent, so no code that talks to Trello is left in it.

@Suite struct NoTrelloInAppTests {
    @Test("T37 the app has no Trello path") func noTrelloPath() throws {
        let banned = ["api.trello.com", "trello.com/c/", "TrelloReader", "AnswerSender", "CardStore.trello"]
        var found: [String] = []
        for folder in ["Sources/CherryCore", "Sources/CherryFlow"] {
            let root = packageRoot.appendingPathComponent(folder)
            let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                for (n, line) in text.components(separatedBy: "\n").enumerated() {
                    for word in banned where line.contains(word) { found.append("\(folder)/\(file.lastPathComponent):\(n + 1): \(word)") }
                }
            }
        }
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }
}
