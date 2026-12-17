import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-363: cherry-agent runs under launchd and never twice. A second `serve` leaves the database and the socket alone. Every sample is invented.

/// Short, so the socket path fits in sun_path.
private func shortFolder() throws -> URL {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-dm-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Where SwiftPM put `cherry-agent`: next to the test bundle.
private func agentBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-agent") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

private final class Output: @unchecked Sendable {
    private let lock = NSLock(); private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

/// A `cherry-agent serve` that keeps running until stopped. The PATH is launchd's, not the shell's.
private final class FirstAgent {
    let process = Process(), output = Output()
    private let pipe = Pipe()
    init(home: URL, db: String, socket: String) throws {
        process.executableURL = try agentBinary()
        process.arguments = ["serve", "--db", db, "--socket", socket, "--dispatcher", home.appendingPathComponent("no-dispatcher").path]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        process.standardOutput = pipe
        process.standardError = pipe
        let output = output
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { output.append(d) }
        }
        try process.run()
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, process.isRunning, !output.text.contains("CherryAgent on ") { usleep(20_000) }
    }
    func stop() {
        pipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

private func runAgent(_ home: URL, _ args: [String]) throws -> (Int32, String) {
    let p = Process()
    p.executableURL = try agentBinary()
    p.arguments = args
    p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

private func mtime(_ path: String) -> Date? { (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date }

@Suite(.serialized) struct DispatcherModeTests {
    @Test("T25 a second agent refuses to start") func secondAgent() throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let db = home.appendingPathComponent("data/cards.sqlite").path, socket = home.appendingPathComponent("s/agent.sock").path
        let first = try FirstAgent(home: home, db: db, socket: socket)
        defer { first.stop() }
        try #require(first.output.text.contains("CherryAgent on "), "first agent printed: \(first.output.text)")
        usleep(300_000) // let the first one finish its start-up writes
        let before = try #require(mtime(db))

        let (status, printed) = try runAgent(home, ["serve", "--db", db, "--socket", socket, "--dispatcher", home.appendingPathComponent("no-dispatcher").path])
        #expect(status == 75)
        #expect(printed.contains("another cherry-agent is running (pid \(first.process.processIdentifier))"), "printed: \(printed)")
        #expect(!printed.contains("CherryAgent on "))
        #expect(mtime(db) == before)
        #expect(FileManager.default.fileExists(atPath: socket))
        #expect(AgentServer.answers(socket))
        #expect(first.process.isRunning)
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("data/agent.lock").path))
    }

    @Test("T25 a socket in use stops a second agent with another database, before it opens one") func socketInUse() throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let socket = home.appendingPathComponent("s/agent.sock").path
        let first = try FirstAgent(home: home, db: home.appendingPathComponent("one/cards.sqlite").path, socket: socket)
        defer { first.stop() }
        try #require(first.output.text.contains("CherryAgent on "), "first agent printed: \(first.output.text)")

        let other = home.appendingPathComponent("two/cards.sqlite").path
        let (status, printed) = try runAgent(home, ["serve", "--db", other, "--socket", socket, "--dispatcher", home.appendingPathComponent("no-dispatcher").path])
        #expect(status == 75)
        #expect(printed.contains("another cherry-agent is running (pid"), "printed: \(printed)")
        #if canImport(Darwin)
        #expect(printed.contains("(pid \(first.process.processIdentifier))"), "printed: \(printed)")
        #endif
        #expect(!FileManager.default.fileExists(atPath: other))
        #expect(AgentServer.answers(socket))
    }

    @Test("T25 the lock is freed when the agent stops, so the next one starts") func lockFreed() throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let db = home.appendingPathComponent("data/cards.sqlite").path, socket = home.appendingPathComponent("s/agent.sock").path
        let first = try FirstAgent(home: home, db: db, socket: socket)
        try #require(first.output.text.contains("CherryAgent on "), "first agent printed: \(first.output.text)")
        first.stop()
        let again = try FirstAgent(home: home, db: db, socket: socket)
        defer { again.stop() }
        #expect(again.output.text.contains("CherryAgent on "), "printed: \(again.output.text)")
    }

    @Test("T25 a lock held in process reports the holder's pid") func inProcess() throws {
        let folder = try shortFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .held = try AgentLock.take(folder: folder.path) else { Issue.record("the first take should hold the lock"); return }
        let file = folder.appendingPathComponent("agent.lock").path
        #expect(try String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "\(getpid())")
    }
}
