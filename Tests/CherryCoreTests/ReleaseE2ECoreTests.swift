import Foundation
import Testing
@testable import CherryCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-387 S5: the app against a real cherry-agent of another version, and the daily look for a newer release, in a temporary
// HOME with a gh that records its arguments. S1 to S4 are in Tests/CherryStoreTests/ReleaseE2ETests.swift. Every sample is
// invented.

private let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func write(_ text: String, _ url: URL, executable: Bool = false) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
}

/// Where SwiftPM put `cherry-agent`: next to the test bundle or in `.build/debug`.
private func agentBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(repoRoot.appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-agent") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

private func run(_ exe: String, _ args: [String], env: [String: String]) throws -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

private final class Output: @unchecked Sendable {
    private let lock = NSLock(); private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

private final class Refusals: @unchecked Sendable {
    private let lock = NSLock(); private var list: [AgentVersionState] = []
    func add(_ s: AgentVersionState) { lock.withLock { list.append(s) } }
    var all: [AgentVersionState] { lock.withLock { list } }
}

/// The keys of one of the app's string catalogs.
private func catalogKeys(_ table: String) throws -> Set<String> {
    let url = repoRoot.appendingPathComponent("Sources/CherryFlow/Resources/\(table).xcstrings")
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    return Set((json?["strings"] as? [String: Any] ?? [:]).keys)
}

@Suite(.serialized) struct ReleaseE2ECoreTests {
    @Test("S5 mismatched versions block writes and a newer release is offered") func s5VersionsAndUpdate() async throws {
        // Short, so the socket path fits in sun_path.
        let home = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-e2c-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent("fakebin"), ghLog = home.appendingPathComponent("gh.log")
        let env = ["HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        let agent = try agentBinary().path
        // gh: records its arguments; the release list has a newer release, a newer draft and an older one.
        try write("""
        #!/bin/bash
        printf '%s\\n' "$*" >> "\(ghLog.path)"
        case "$1 $2" in
          "api repositories/"*) cat <<'JSON'
        [{"tag_name":"v99.0.0","draft":true,"html_url":"https://github.com/acme/cherry-flow/releases/tag/v99.0.0"},
         {"tag_name":"v98.1.0","draft":false,"html_url":"https://github.com/acme/cherry-flow/releases/tag/v98.1.0"},
         {"tag_name":"v0.0.1","draft":false,"html_url":"https://github.com/acme/cherry-flow/releases/tag/v0.0.1"}]
        JSON
            exit 0 ;;
          "auth status") exit 1 ;;
        esac
        exit 0
        """, bin.appendingPathComponent("gh"), executable: true)

        // An agent with a card to move and a decision to answer.
        let made = Int(Date().addingTimeInterval(-3_600).timeIntervalSince1970), asked = Date().addingTimeInterval(-600)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ids = [String(format: "%08x", made) + "0000000000000001", String(format: "%08x", made + 1) + "0000000000000002"]
        let board = home.appendingPathComponent("board.json"), actions = home.appendingPathComponent("actions.json"), state = home.appendingPathComponent("state.json")
        try write("""
        {"id":"b0000000000000000000e2e5","name":"Board","labels":[],
         "lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-ready","name":"Ready","pos":2},{"id":"l-need","name":"Needs you","pos":3}],
         "cards":[{"id":"\(ids[0])","shortLink":"E2s00001","name":"[Alpha] Move me","desc":"Repo: acme/pilot","idList":"l-todo","pos":1},
                  {"id":"\(ids[1])","shortLink":"E2s00002","name":"[Alpha] Answer me","desc":"Repo: acme/pilot","idList":"l-need","pos":2}]}
        """, board)
        try write(#"[{"type":"commentCard","date":"\#(iso.string(from: asked))","data":{"text":"Dispatcher | Sergio ask: Keep the old export?","card":{"id":"\#(ids[1])"}}}]"#, actions)
        var asking = DispatcherCardRecord(shortLink: "E2s00002", business: "Alpha", repo: "acme/pilot", startedAt: asked.addingTimeInterval(-3_600))
        asking.phase = .asking; asking.phaseAt = asked; asking.askAt = asked
        var nodeState = DispatcherState()
        nodeState.cards["E2s00002"] = asking
        try Data(try DispatcherState.encoder().encode(nodeState)).write(to: state)
        #expect(try run(agent, ["import", "--board", board.path, "--actions", actions.path], env: env).status == 0)
        #expect(try run(agent, ["import-state", state.path], env: env).out.contains("imported 1, unknown 0"))

        let serve = Process(), output = Output(), pipe = Pipe()
        serve.executableURL = URL(fileURLWithPath: agent)
        serve.arguments = ["serve"]
        serve.environment = env
        serve.standardOutput = pipe
        serve.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { output.append(d) }
        }
        try serve.run()
        defer {
            pipe.fileHandleForReading.readabilityHandler = nil
            if serve.isRunning { serve.terminate() }
            serve.waitUntilExit()
        }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, serve.isRunning, !output.text.contains("CherryAgent on ") { usleep(20_000) }
        try #require(output.text.contains("CherryAgent on "), "agent printed: \(output.text)")
        let socket = CherryApp.defaultSocket(home: home)
        func changes() throws -> String { try run(agent, ["changes", "--since", "2000-01-01T00:00:00Z"], env: env).out }

        // The agent's /health says its version; this app is another one.
        let older = "0.0.9"
        try #require(older != appVersion)
        let gate = AgentWriteGate(socket: socket, app: older)
        #expect(gate.versionState() == .mismatch(app: older, agent: appVersion))
        let text = agentMismatchText(app: older, agent: appVersion)
        #expect(text == "Cherry Flow's background agent is version \(appVersion); this app is \(older). Run the installer from Settings ▸ Agent.")
        #expect(try catalogKeys("Agent").contains("Open Settings ▸ Agent"))

        // Moving a card and answering a decision are both refused before they leave the app; reads still work.
        let before = try changes()
        let move = try #require(agentRoute(CherryWriter().move(card: "CF-1", toList: "l-ready")))
        let answer = try #require(agentRoute(CherryWriter().answer(card: "CF-2", text: "Keep it.", ask: nil)))
        for write in [move, answer] {
            #expect(gate.send(write) == .refused(.mismatch(app: older, agent: appVersion), text))
        }
        let refusals = Refusals()
        let web = AppWeb(socket: socket, app: older) { refusals.add($0) }
        let reply = await web.send(move)
        #expect(reply.status == agentWriteRefusedStatus)
        #expect((try? JSONSerialization.jsonObject(with: reply.data) as? [String: String])?["error"] == text)
        #expect(refusals.all == [.mismatch(app: older, agent: appVersion)])
        let read = try #require(agentRoute(CherryApp.reader(config: nil).board()))
        guard case .answered(200, let lists) = gate.send(read) else { Issue.record("a read was refused"); return }
        #expect(try decodeLists(lists).first { $0.name == "To Do" }?.cards.map(\.id) == ["CF-1"])
        #expect(try changes() == before, "a refused write reached the agent")

        // The same writes from an app of the agent's version go through.
        let same = AgentWriteGate(socket: socket)
        guard case .answered(200, _) = same.send(move) else { Issue.record("the move was not taken"); return }
        guard case .answered(200, _) = same.send(answer) else { Issue.record("the answer was not taken"); return }
        #expect(try changes().contains("\tCF-2\tcomment\tuser\tKeep it."))

        // The daily look: gh finds a newer release, and the Overview line names it.
        let found = await UpdateCheck.lookup(runner: ProcessRunner(environment: env), current: appVersion)
        let offer = try #require(found.offer, "lookup: \(found)")
        #expect(offer.tag == "v98.1.0" && offer.url.absoluteString == "https://github.com/acme/cherry-flow/releases/tag/v98.1.0")
        let ghCalls = ((try? String(contentsOf: ghLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        #expect(ghCalls.last == "api repositories/\(UpdateCheck.repoID)/releases?per_page=30", "gh: \(ghCalls)")
        #expect(updateLineShows(offer: offer, dismissedTag: nil))
        let line = "Cherry Flow %@ is available"
        #expect(try catalogKeys("Update").contains(line))
        #expect(String(format: line, offer.tag) == "Cherry Flow v98.1.0 is available")
    }
}
