import Foundation
import Testing

// CF-386: a colleague's Mac has no ~/OpenBot, so nothing the app, the tools or the scripts ship may point at it.

private let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The owner's old launchd labels, spelled in pieces so this file does not carry them whole.
private let oldOwner = "com." + "sergio" + "cleto"
private let oldLabels = [oldOwner, oldOwner + ".cherry-agent", oldOwner + ".openbot-dispatcher", oldOwner + ".openbot-watchdog"]

/// Every file under `Sources/` and `scripts/` with each line that contains `needle`, ignoring case.
private func hits(_ needle: String) -> [String] {
    var found: [String] = []
    for folder in ["Sources", "scripts"] {
        let base = repoRoot.appendingPathComponent(folder)
        guard let walk = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey]) else { continue }
        for case let url as URL in walk {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for (n, line) in text.components(separatedBy: "\n").enumerated() where line.lowercased().contains(needle.lowercased()) {
                found.append("\(url.path.dropFirst(repoRoot.path.count + 1)):\(n + 1)")
            }
        }
    }
    return found
}

@Suite struct NoOpenBotTests {
    @Test("T38 nothing names OpenBot")
    func nothingNamesOpenBot() {
        #expect(hits("openbot") == [])
        for label in oldLabels { #expect(hits(label) == [], "\(label)") }
    }

    @Test("T38 no Trello API or t3ctl left in Sources and scripts")
    func noTrelloOrT3ctl() {
        #expect(hits("api.trello.com") == [])
        #expect(hits("t3" + "ctl") == [])
    }
}
