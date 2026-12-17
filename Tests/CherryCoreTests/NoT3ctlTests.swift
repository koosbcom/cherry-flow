import Foundation
import Testing
@testable import CherryCore

// CF-373: a colleague's Mac has neither node nor T3's Node command-line tool, so no source may run them.

@Suite struct NoT3ctlTests {
    /// Every Swift file under Sources/, with its path from the package root.
    static func sources() throws -> [(path: String, text: String)] {
        let root = packageRoot.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return try files.filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }.map { url in
            (String(url.path.dropFirst(packageRoot.path.count + 1)), try String(contentsOf: url, encoding: .utf8))
        }
    }

    @Test("T10 no source runs node or t3ctl") func noNodeNoT3ctl() throws {
        let files = try Self.sources()
        #expect(files.count > 50)
        // An argument list whose first element is the literal "node": `["node", …]`.
        let startsWithNode = /\[\s*"node"\s*[,\]]/
        let nodeLists = files.filter { $0.text.contains(startsWithNode) }.map(\.path)
        #expect(nodeLists.isEmpty, "argument lists starting with node in \(nodeLists)")
        let tool = "t3" + "ctl"
        let named = files.filter { $0.text.localizedCaseInsensitiveContains(tool) }.map(\.path)
        #expect(named.isEmpty, "\(tool) named in \(named)")
    }
}
