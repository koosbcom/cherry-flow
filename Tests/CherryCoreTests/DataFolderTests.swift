import Foundation
import Testing
@testable import CherryCore

// CF-386: the data folder, the Keychain service and where the app reads the dispatcher's state and events.

private func tempHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("cf386-home-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

/// Where SwiftPM put `cherry-agent`: next to the test bundle or in `.build/debug`.
private func agentBinary() throws -> URL {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(repo.appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-agent") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

@Suite struct DataFolderTests {
    @Test("T39 default data folder")
    func defaultDataFolder() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let data = cherryDataFolder(home: home)
        #expect(data.path == home.path + "/Library/Application Support/Cherry Flow")
        // The app, with no folder ever set: state and events come from the data folder in every mode.
        for mode: DispatcherMode? in [nil, .off, .shadow, .live] {
            let files = dispatcherReadFiles(data: data, legacy: nil, mode: mode)
            #expect(files.state.path == data.path + "/state.json")
            #expect(files.events.path == data.path + "/events.jsonl")
        }
    }

    @Test("T39 default data folder: cherry-agent with no options")
    func agentDefaultDataFolder() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let p = Process(), out = Pipe()
        p.executableURL = try agentBinary()
        p.arguments = ["paths"]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        p.standardOutput = out; p.standardError = out
        try p.run(); p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let data = home.path + "/Library/Application Support/Cherry Flow"
        #expect(p.terminationStatus == 0, "\(text)")
        #expect(text.components(separatedBy: "\n").filter { !$0.isEmpty } == [
            "data \(data)", "database \(data)/cherry-flow.sqlite", "socket \(data)/agent.sock", "dispatcher none",
        ])
        // Printing the paths makes nothing.
        #expect(!FileManager.default.fileExists(atPath: data))
    }

    @Test("an older dispatcher folder only gives Node's events, and only in shadow")
    func legacyFolderOnlyInShadow() {
        let data = URL(fileURLWithPath: "/tmp/cf/data"), node = URL(fileURLWithPath: "/tmp/cf/node")
        let shadow = dispatcherReadFiles(data: data, legacy: node, mode: .shadow)
        #expect(shadow.events.path == "/tmp/cf/node/events.jsonl")
        #expect(shadow.state.path == "/tmp/cf/data/state.json")
        for mode: DispatcherMode? in [nil, .off, .live] {
            #expect(dispatcherReadFiles(data: data, legacy: node, mode: mode) == DispatcherReadFiles(state: data.appendingPathComponent("state.json"), events: data.appendingPathComponent("events.jsonl")))
        }
    }

    @Test("the app's snapshot reads events from <data>/events.jsonl")
    func snapshotReadsDataEvents() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let data = cherryDataFolder(home: home)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("""
        {"t":"2026-12-08T11:00:00.000Z","card":"CF-1","from":"todo","to":"building"}
        {"t":"2026-12-08T11:30:00.000Z","card":"CF-1","from":"building","to":"verifying"}

        """.utf8).write(to: data.appendingPathComponent("events.jsonl"))
        let snap = try readDispatcherSnapshot(dispatcherReadFiles(data: data, legacy: nil, mode: .live))
        #expect(snap.data.events.map(\.card) == ["CF-1", "CF-1"])
        #expect(snap.data.cards.isEmpty) // no state.json yet: nothing, and no error
    }

    @Test("a fresh data folder reads as an empty dispatcher, a garbled state.json throws")
    func freshAndGarbled() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let data = cherryDataFolder(home: home)
        let files = dispatcherReadFiles(data: data, legacy: nil, mode: nil)
        let fresh = try readDispatcherSnapshot(files)
        #expect(fresh.data.cards.isEmpty && fresh.data.events.isEmpty && fresh.events.isEmpty)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: files.state)
        #expect(throws: (any Error).self) { try readDispatcherSnapshot(files) }
    }

    @Test("the agent's state is mirrored to state.json after each save")
    func mirroredState() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let primary = DispatcherFileState(url: home.appendingPathComponent("db-state.json"))
        let mirror = cherryDataFolder(home: home).appendingPathComponent("state.json")
        let state = MirroredState(primary, mirror: mirror)
        try state.save(Data(#"{"cards":{}}"#.utf8))
        #expect(try Data(contentsOf: mirror) == Data(#"{"cards":{}}"#.utf8))
        #expect(try state.load() == Data(#"{"cards":{}}"#.utf8))
    }

    @Test("decision 9: the Keychain service is Cherry Flow")
    func keychainService() {
        #expect(CherryKeychain.service == "Cherry Flow")
        #expect(CherryKeychain.t3Account == "t3-token")
    }
}
