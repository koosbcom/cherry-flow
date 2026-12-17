import Foundation
import Testing
@testable import CherryCore

// CF-380: every test of the Node dispatcher has its Swift port. Fixtures/dispatcher/node-tests.txt lists them as
// "<file> :: <title>" (lines starting with # are tests the port leaves out on purpose); each must be a Swift test whose display
// name is "N <file> <title>", in one of the Tests/CherryCoreTests/Dispatcher*Tests.swift files, and no port may name a test the
// list does not have.

private let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

/// The display names starting with "N " in the Dispatcher*Tests.swift files.
private func portedTitles() throws -> [String] {
    let files = try FileManager.default.contentsOfDirectory(atPath: testsDir.path)
        .filter { $0.hasPrefix("Dispatcher") && $0.hasSuffix("Tests.swift") }.sorted()
    #expect(!files.isEmpty)
    let title = JSRegex(#"@Test\("(N [^"\n]*)""#)
    return try files.flatMap { f in
        title.all(try String(contentsOf: testsDir.appendingPathComponent(f), encoding: .utf8)).compactMap { $0[1] }
    }
}

@Suite struct DispatcherPortInventoryTests {
    @Test("T13 every Node test has its Swift port")
    func everyNodeTest() throws {
        let list = try String(contentsOf: testsDir.appendingPathComponent("Fixtures/dispatcher/node-tests.txt"), encoding: .utf8)
        let wanted = list.components(separatedBy: "\n").filter { !$0.isEmpty && !$0.hasPrefix("#") }.map { line -> String in
            let parts = line.components(separatedBy: " :: ")
            return "N \(parts[0]) \(parts.dropFirst().joined(separator: " :: "))"
        }
        let ported = try portedTitles()
        #expect(wanted.count == 195)
        for w in wanted { #expect(ported.contains(w), "no port of: \(w)") }
        for p in ported { #expect(wanted.contains(p), "a port of a test node-tests.txt does not list: \(p)") }
        #expect(ported.count == wanted.count, "each Node test is ported once")
    }
}
