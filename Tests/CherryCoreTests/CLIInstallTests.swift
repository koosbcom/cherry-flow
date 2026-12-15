@testable import CherryCore
import Foundation
import Testing

// CF-302: the CLI sits at a fixed path in Cherry Flow's data folder, a link to the copy inside the app.
@Suite struct CLIInstallTests {
    func tempHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cli-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A tiny executable script standing in for the bundled CLI.
    func fakeBinary(in folder: URL, name: String, prints: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try "#!/bin/sh\necho \(prints)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    func run(_ url: URL) throws -> String {
        let p = Process()
        p.executableURL = url
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test("T1 caminho fixo") func fixedPath() {
        #expect(cherryFlowCLIURL(home: URL(fileURLWithPath: "/tmp/h")).path == "/tmp/h/Library/Application Support/Cherry Flow/bin/cherry-flow")
    }

    @Test("T2 cria o link") func createsLink() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let binary = try fakeBinary(in: home, name: "cherry-flow-a", prints: "a")
        #expect(try installCLILink(bundleBinary: binary, home: home))
        let link = cherryFlowCLIURL(home: home)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == binary.path)
        #expect(try run(link) == "a")
    }

    @Test("T3 idempotente e atualiza") func idempotentAndUpdates() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let a = try fakeBinary(in: home, name: "cherry-flow-a", prints: "a")
        let b = try fakeBinary(in: home, name: "cherry-flow-b", prints: "b")
        let link = cherryFlowCLIURL(home: home)
        #expect(try installCLILink(bundleBinary: a, home: home))
        #expect(try installCLILink(bundleBinary: a, home: home))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == a.path)
        #expect(try installCLILink(bundleBinary: b, home: home))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == b.path)
        #expect(try run(link) == "b")
    }

    @Test("T4 não apaga arquivo comum") func keepsRegularFile() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let binary = try fakeBinary(in: home, name: "cherry-flow-a", prints: "a")
        let link = cherryFlowCLIURL(home: home)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "mine".write(to: link, atomically: true, encoding: .utf8)
        #expect(try installCLILink(bundleBinary: binary, home: home) == false)
        #expect(try String(contentsOf: link, encoding: .utf8) == "mine")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil)
    }

    static let appFile = "Sources/CherryFlow/AppModel+CLILink16.swift"

    @Test("T5 localização") func localized() throws {
        let lines = try sourceLines(Self.appFile)
        #expect(unlocalizedLiterals(in: lines) == [])
        #expect(untranslatedSentences(in: lines, allow: "AppMessages") == [])
    }
}
