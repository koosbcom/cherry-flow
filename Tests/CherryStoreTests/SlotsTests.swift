import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-375: slots in CherryAgent. A real agent (Store, Router, AgentServer) on a temporary socket and data folder, with a
// clock the test moves; `slot run` goes through the real cherry-flow binary. Every name is invented. No network.

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = Date(timeIntervalSince1970: 1_900_000_000)
    let start = Date(timeIntervalSince1970: 1_900_000_000)
    var now: Date { lock.withLock { t } }
    func set(minutes: Double) { lock.withLock { t = start.addingTimeInterval(minutes * 60) } }
}

/// One CherryAgent with slots, serving on its own thread until `stop()`.
private final class SlotHub: @unchecked Sendable {
    let data: URL
    let clock = Clock()
    let server: AgentServer
    var socket: String { data.appendingPathComponent("agent.sock").path }
    var config: URL { data.appendingPathComponent("dispatcher.json") }
    private let lock = NSLock()
    private var stopped = false, done = false

    init(slots: Bool = true) throws {
        // Short path under /tmp so the socket path stays below the 104-byte limit.
        data = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf375-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let store = try Store(path: data.appendingPathComponent("db.sqlite").path)
        let clock = self.clock
        let table = slots ? Slots(config: data.appendingPathComponent("dispatcher.json"), now: { clock.now }) : nil
        server = try AgentServer(socket: data.appendingPathComponent("agent.sock").path, router: Router(store: store, dispatcher: { nil }, slots: table))
        Thread { [self] in
            while !self.isStopped { self.server.serveOne(waitingAtMost: 50) }
            self.lock.withLock { self.done = true }
        }.start()
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        lock.withLock { stopped = true }
        while !lock.withLock({ done }) { usleep(10_000) }
        server.close()
        try? FileManager.default.removeItem(at: data)
    }

    func write(_ json: String) throws { try Data(json.utf8).write(to: config) }

    func take(pid: Int32 = getpid(), _ command: String = "swift test") throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: ["pid": Int(pid), "command": command])
        let r = try #require(agentRequest(socket: socket, method: "POST", target: "/agent/slots/take", body: body))
        #expect(r.status == 200, "\(String(decoding: r.data, as: UTF8.self))")
        return try #require(try JSONSerialization.jsonObject(with: r.data) as? [String: Any])
    }

    func granted(pid: Int32 = getpid()) throws -> Bool { try take(pid: pid)["granted"] != nil }

    func status() throws -> (slots: Int, minutes: Int, holders: [[String: Any]]) {
        let r = try #require(agentRequest(socket: socket, method: "GET", target: "/agent/slots", body: nil))
        let o = try #require(try JSONSerialization.jsonObject(with: r.data) as? [String: Any])
        return (o["slots"] as? Int ?? -1, o["slotMinutes"] as? Int ?? -1, o["holders"] as? [[String: Any]] ?? [])
    }

    var env: [String: String] { ["PATH": "/usr/bin:/bin", "HOME": data.path, "CHERRY_FLOW_SOCKET": socket] }
}

private func cherryFlowBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-flow") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-flow is not built; run swift build first")
}

/// The real binary, started and left running; `finish()` waits and returns code, stdout and stderr.
private final class CLI {
    let process = Process()
    private let out = Pipe(), err = Pipe()
    init(_ args: [String], env: [String: String]) throws {
        process.executableURL = try cherryFlowBinary()
        process.arguments = args
        process.environment = env
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
    }
    func finish(within seconds: Double = 20) -> (code: Int32, out: String, err: String) {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        return (process.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }
}

private func cli(_ args: [String], env: [String: String]) throws -> (code: Int32, out: String, err: String) { try CLI(args, env: env).finish() }

@Suite(.serialized) struct SlotsTests {
    @Test("T27 fourth slot waits, expiry frees it") func fourthWaits() throws {
        let hub = try SlotHub(); defer { hub.stop() }
        try hub.write(#"{"slots": 3}"#)
        for minute in [0.0, 5, 10] {
            hub.clock.set(minutes: minute)
            #expect(try hub.granted())
        }
        let fourth = try CLI(["slot", "run", "--", "sh", "-c", "echo entered"], env: hub.env)
        usleep(1_500_000)
        #expect(fourth.process.isRunning, "the fourth must wait while three slots are taken")
        #expect(try hub.status().holders.count == 3)
        // 45 minutes after the first take only the first has run out.
        hub.clock.set(minutes: 45)
        let r = fourth.finish()
        #expect(r.code == 0, "stderr: \(r.err)")
        #expect(r.out == "entered\n")
        #expect(r.err.contains("waiting for a slot (3 of 3 in use)"))
        // Two takes left, and the fourth gave its slot back.
        #expect(try hub.status().holders.count == 2)
    }

    @Test("The owner's exit frees its slot before it expires") func ownerExits() throws {
        let hub = try SlotHub(); defer { hub.stop() }
        try hub.write(#"{"slots": 1}"#)
        let owner = Process()
        owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
        owner.arguments = ["30"]
        try owner.run()
        #expect(try hub.granted(pid: owner.processIdentifier))
        #expect(try !hub.granted())
        #expect(try hub.status().holders.map { $0["pid"] as? Int } == [Int(owner.processIdentifier)])
        owner.terminate()
        owner.waitUntilExit()
        // Same clock: no expiry, only the exit.
        #expect(try hub.granted())
    }

    @Test("slot run -- sh -c 'exit 7' exits 7 and gives the slot back") func exitStatus() throws {
        let hub = try SlotHub(); defer { hub.stop() }
        let r = try cli(["slot", "run", "--", "sh", "-c", "exit 7"], env: hub.env)
        #expect(r.code == 7, "stderr: \(r.err)")
        #expect(try hub.status().holders.isEmpty)
    }

    @Test("slots come from dispatcher.json") func fromConfig() throws {
        let hub = try SlotHub(); defer { hub.stop() }
        try hub.write(#"{"slots": 2, "slotMinutes": 10}"#)
        #expect(try hub.granted())
        hub.clock.set(minutes: 1)
        #expect(try hub.granted())
        #expect(try !hub.granted())
        hub.clock.set(minutes: 10)
        #expect(try hub.granted(), "ten minutes free the first slot")
        #expect(try !hub.granted())
        // Read again at the next request: no restart.
        try hub.write(#"{"slots": 3, "slotMinutes": 10}"#)
        #expect(try hub.granted())
        let full = try hub.status()
        #expect(full.slots == 3 && full.minutes == 10 && full.holders.count == 3)
        // No keys: 3 and 45.
        try hub.write("{}")
        #expect(try hub.status().slots == 3 && hub.status().minutes == 45)
        // A file the checks refuse keeps the values before it.
        try hub.write(#"{"slots": 2, "slotMinutes": 10}"#)
        #expect(try hub.status().slots == 2)
        for bad in ["not json", #"{"slots": "many"}"#, #"{"slots": 4, "owner": "SET_FROM_SETUP"}"#] {
            try hub.write(bad)
            let s = try hub.status()
            #expect(s.slots == 2 && s.minutes == 10, "\(bad)")
        }
    }

    @Test("slot run with no agent runs the command without a slot") func noAgent() throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf375-none-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // A missing socket file, and a socket file nobody listens on (ECONNREFUSED).
        let missing = dir.appendingPathComponent("missing.sock").path, refused = dir.appendingPathComponent("refused.sock").path
        let fd = socket(AF_UNIX, streamType, 0) // Int32 on Linux, as Agent.swift sets it
        var addr = AgentServer.address(refused)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        #expect(bound == 0)
        defer { close(fd) }
        for path in [missing, refused] {
            let r = try cli(["slot", "run", "--", "sh", "-c", "echo ran; exit 3"], env: ["PATH": "/usr/bin:/bin", "HOME": dir.path, "CHERRY_FLOW_SOCKET": path])
            #expect(r.code == 3)
            #expect(r.out == "ran\n")
            #expect(r.err == "cherry-flow: agent not reachable at \(path); running without a slot\n")
        }
    }

    @Test("An agent that refuses the slot stops the run: exit 2, nothing runs") func agentRefuses() throws {
        let hub = try SlotHub(slots: false); defer { hub.stop() }
        let marker = hub.data.appendingPathComponent("ran")
        let r = try cli(["slot", "run", "--", "touch", marker.path], env: hub.env)
        #expect(r.code == 2)
        #expect(r.err.contains("hands out no slots"))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("slot status prints the holders") func status() throws {
        let hub = try SlotHub(); defer { hub.stop() }
        _ = try hub.take("swift build -c release")
        let r = try cli(["slot", "status"], env: hub.env)
        #expect(r.code == 0, "stderr: \(r.err)")
        let lines = r.out.split(separator: "\n").map(String.init)
        #expect(lines.first == "slots 1/3, 45 min each")
        #expect(lines.count == 2 && lines[1].hasPrefix("\(getpid())\t") && lines[1].hasSuffix("\tswift build -c release"))
    }
}
