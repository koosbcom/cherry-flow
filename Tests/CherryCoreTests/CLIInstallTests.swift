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

    @Test("CF-302 F1 a troca nunca deixa o caminho sem link") func swapKeepsPath() async throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let a = try fakeBinary(in: home, name: "cherry-flow-a", prints: "a")
        let b = try fakeBinary(in: home, name: "cherry-flow-b", prints: "b")
        let link = cherryFlowCLIURL(home: home)
        try installCLILink(bundleBinary: a, home: home)
        let done = Flag()
        let reader = Task.detached { () -> Int in
            var missing = 0
            while !done.value { if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil { missing += 1 } }
            return missing
        }
        for i in 0..<500 { try installCLILink(bundleBinary: i % 2 == 0 ? b : a, home: home) }
        done.set()
        #expect(await reader.value == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: link.deletingLastPathComponent().path) == ["cherry-flow"])
    }

    @Test("CF-302 F2 duas instalações ao mesmo tempo dão certo") func concurrentInstalls() async throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let a = try fakeBinary(in: home, name: "cherry-flow-a", prints: "a")
        let link = cherryFlowCLIURL(home: home)
        for _ in 0..<200 {
            try? FileManager.default.removeItem(at: link)
            let results = try await withThrowingTaskGroup(of: Bool.self) { group in
                for _ in 0..<16 { group.addTask { try installCLILink(bundleBinary: a, home: home) } }
                return try await group.reduce(into: [Bool]()) { $0.append($1) }
            }
            #expect(results == Array(repeating: true, count: 16))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == a.path)
        }
    }

    @Test("CF-302 F3 um arquivo comum criado durante a instalação fica intacto") func regularFileRace() async throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let a = try fakeBinary(in: home, name: "cherry-flow-a", prints: "a")
        let link = cherryFlowCLIURL(home: home)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        for _ in 0..<300 {
            try? FileManager.default.removeItem(at: link)
            let path = link.path
            // Someone writes their own file at the path, created only if nothing is there, while the app installs.
            let writer = Task.detached { () -> Bool in
                let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                guard fd >= 0 else { return false }
                _ = "mine".withCString { write(fd, $0, 4) }
                close(fd)
                return true
            }
            let installed = try await Task.detached { try installCLILink(bundleBinary: a, home: home) }.value
            let wrote = await writer.value
            if wrote {
                #expect(installed == false)
                #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: path)) == nil)
                #expect(try String(contentsOf: link, encoding: .utf8) == "mine")
            } else {
                #expect(installed)
                #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path) == a.path)
            }
        }
    }

    static let appFile = "Sources/CherryFlow/AppModel+CLILink16.swift"

    @Test("T5 localização") func localized() throws {
        let lines = try sourceLines(Self.appFile)
        #expect(unlocalizedLiterals(in: lines) == [])
        #expect(untranslatedSentences(in: lines, allow: "AppMessages") == [])
    }
}

/// A stop signal shared with a reader thread.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var value: Bool { lock.withLock { raised } }
    func set() { lock.withLock { raised = true } }
}
