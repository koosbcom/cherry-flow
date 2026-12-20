import Foundation
import Testing

@Suite struct NoOpenBotSourcesTests {
    @Test("T8 no source file names OpenBot") func noOpenBot() throws {
        // Tests/CherryCoreTests/<this file> → repo root → Sources
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let walker = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: [.isRegularFileKey]))
        var hits: [String] = []
        for case let file as URL in walker {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for (n, line) in text.components(separatedBy: "\n").enumerated() where line.range(of: "openbot", options: .caseInsensitive) != nil {
                hits.append("\(file.path.replacingOccurrences(of: sources.path + "/", with: "Sources/")):\(n + 1)")
            }
        }
        #expect(hits.isEmpty, "\(hits.joined(separator: "\n"))")
    }
}
