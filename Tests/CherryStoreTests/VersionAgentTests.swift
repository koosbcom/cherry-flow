import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-365 (T43): the agent reports the version from VERSION, over /health and with --version. Invented data only.
private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private func versionFile() throws -> String {
    try String(contentsOf: repo.appendingPathComponent("VERSION"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Where SwiftPM put `cherry-agent`: next to the test bundle or in `.build/debug`.
private func agentBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(repo.appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-agent") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

/// Collects what a child process prints, from another thread.
private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

@Suite struct VersionAgentTests {
    @Test("T43 GET /health carries the version") func healthRoute() throws {
        let r = Router(store: try Store(path: ":memory:"), dispatcher: { nil })
        let reply = r.handle(HTTPRequest(method: "GET", path: "/health"))
        let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        #expect(reply.status == 200 && body["ok"] as? Bool == true && body["version"] as? String == appVersion)
    }

    @Test("T43 cherry-agent --version prints VERSION") func versionFlag() throws {
        let p = Process()
        p.executableURL = try agentBinary()
        p.arguments = ["--version"]
        p.environment = ["HOME": FileManager.default.temporaryDirectory.path, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        let printed = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let version = try versionFile()
        #expect(p.terminationStatus == 0)
        #expect(printed == version + "\n")
    }

    @Test("T43 a real agent answers /health with the VERSION file's version") func realAgent() throws {
        // Short path under /tmp so the Unix socket path stays below the 104-byte limit.
        let home = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-ver-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let socket = home.appendingPathComponent("agent.sock").path
        let p = Process()
        p.executableURL = try agentBinary()
        p.arguments = ["serve", "--db", home.appendingPathComponent("db.sqlite").path, "--socket", socket, "--dispatcher", home.appendingPathComponent("dispatcher").path]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe(), output = Output()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { output.append(d) }
        }
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        try p.run()
        defer {
            pipe.fileHandleForReading.readabilityHandler = nil
            if p.isRunning { p.terminate() }
            if exited.wait(timeout: .now() + .seconds(5)) == .timedOut { kill(p.processIdentifier, SIGKILL) }
        }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, p.isRunning, !output.text.contains("CherryAgent on ") { usleep(20_000) }
        try #require(output.text.contains("CherryAgent on "), "cherry-agent did not start: \(output.text)")
        let reply = try #require(agentHTTP(socket: socket, method: "GET", target: "/health", timeout: 10))
        let body = try #require(try JSONSerialization.jsonObject(with: reply.data) as? [String: Any])
        #expect(reply.status == 200 && body["ok"] as? Bool == true)
        let version = try versionFile()
        #expect(body["version"] as? String == version)
    }
}
