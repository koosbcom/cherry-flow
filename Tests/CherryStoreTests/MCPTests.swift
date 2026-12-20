import Foundation
import Testing
import CherryCore
@testable import CherryStore

// Spec: specs/step-3d-mcp.md. Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private final class Clock: @unchecked Sendable { var t = noon; func tick() -> Date { t += 1; return t } }

/// A real store and router, reached the way the socket would reach them.
private func agent() throws -> (Store, AgentCall) {
    let s = try Store(path: ":memory:", now: Clock().tick)
    let board = """
    {"id":"b","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-need","name":"Needs Sergio","pos":5},{"id":"l-done","name":"Done","pos":6},{"id":"l-back","name":"Backlog","pos":0}],
     "cards":[{"id":"\(tid(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] Ready one","desc":"Repo: acme/shop","idList":"l-todo","pos":1},
              {"id":"\(tid(60, "bbbbbbbbbbbbbbbb"))","shortLink":"Bbbb2222","name":"[Shop] Asking","desc":"Repo: acme/shop","idList":"l-need","pos":1},
              {"id":"\(tid(30, "cccccccccccccccc"))","shortLink":"Cccc3333","name":"[Shop] Shipped","desc":"Repo: acme/shop","idList":"l-done","pos":1}]}
    """
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let actions = #"[{"type":"commentCard","date":"\#(f.string(from: noon.addingTimeInterval(-600)))","data":{"text":"Dispatcher | Sergio ask: Verifier run failed: error. Reply anything to re-run verification.","card":{"id":"\#(tid(60, "bbbbbbbbbbbbbbbb"))"}}}]"#
    _ = try s.importBoard(Data(board.utf8), actions: Data(actions.utf8))
    let router = Router(store: s, dispatcher: { DispatcherData(cards: ["CF-2": CardState(shortLink: "Bbbb2222", repo: "acme/shop", phase: .asking, phaseAt: noon.addingTimeInterval(-600), askAt: noon.addingTimeInterval(-600))]) })
    let call: AgentCall = { method, target, body in
        let parts = target.split(separator: "?", maxSplits: 1)
        let r = router.handle(HTTPRequest(method: method, path: String(parts[0]), query: parts.count > 1 ? formDecode(String(parts[1])) : [:], headers: body == nil ? [:] : ["content-type": "application/json"], body: body ?? Data()))
        return (r.status, r.body)
    }
    return (s, call)
}
private func rpc(_ server: MCPServer, _ json: String) throws -> [String: Any]? {
    guard let out = server.handle(Data(json.utf8)) else { return nil }
    return try JSONSerialization.jsonObject(with: out) as? [String: Any]
}
private func text(_ reply: [String: Any]?) -> (String, Bool) {
    let result = reply?["result"] as? [String: Any]
    let content = (result?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    return (content, result?["isError"] as? Bool ?? false)
}

@Suite struct MCPTests {
    @Test("M1 speaks MCP over JSON-RPC") func protocolBasics() throws {
        let server = MCPServer(call: { _, _, _ in nil })
        let hello = try rpc(server, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test-client","version":"1"}}}"#)
        let result = hello?["result"] as? [String: Any]
        #expect(hello?["id"] as? Int == 1 && result?["protocolVersion"] as? String == "2025-03-26")
        #expect((result?["serverInfo"] as? [String: Any])?["name"] as? String == "cherry-flow" && (result?["capabilities"] as? [String: Any])?["tools"] != nil)
        let odd = try rpc(server, #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        #expect((odd?["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
        #expect(try rpc(server, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        #expect((try rpc(server, #"{"jsonrpc":"2.0","id":"p","method":"ping"}"#))?["id"] as? String == "p")
        #expect(((try rpc(server, #"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#))?["error"] as? [String: Any])?["code"] as? Int == -32601)
        #expect(((try rpc(server, "{nope"))?["error"] as? [String: Any])?["code"] as? Int == -32700)
    }

    @Test("M2 lists five tools, each saying what it may do") func tools() throws {
        let list = try rpc(MCPServer(call: { _, _, _ in nil }), #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let tools = ((list?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        #expect(Set(tools.compactMap { $0["name"] as? String }) == ["cherry_flow_board", "cherry_flow_card", "cherry_flow_create_task", "cherry_flow_answer", "cherry_flow_done_since"])
        for t in tools {
            #expect(((t["description"] as? String) ?? "").count > 40)
            #expect((t["inputSchema"] as? [String: Any])?["type"] as? String == "object")
        }
        let create = tools.first { $0["name"] as? String == "cherry_flow_create_task" }
        #expect((((create?["inputSchema"] as? [String: Any])?["required"]) as? [String]).map(Set.init) == ["list", "title", "description", "agent"])
        #expect((create?["description"] as? String)?.contains("Backlog") == true)
    }

    @Test("M3 calls reach the agent routes, refusals come back as readable tool errors") func calls() throws {
        let (store, call) = try agent()
        let server = MCPServer(call: call)
        func tool(_ name: String, _ args: String) throws -> (String, Bool) { text(try rpc(server, #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(args)}}"#)) }
        let made = try tool("cherry_flow_create_task", #"{"list":"Backlog","title":"An idea","description":"later","agent":"Shop Planner"}"#)
        #expect(!made.1 && made.0.contains("CF-4"))
        #expect(try store.changes(since: .distantPast).last?.author == "agent:Shop Planner")
        let refused = try tool("cherry_flow_create_task", #"{"list":"To Do","title":"[Shop] x","description":"","agent":"Shop Planner"}"#)
        #expect(refused.1 && refused.0.contains("Repo:"))
        let ready = try tool("cherry_flow_create_task", #"{"list":"Ready","title":"[Shop] x","description":"","agent":"Shop Planner"}"#)
        #expect(ready.1 && ready.0.contains("To Do or Backlog"))
        let card = try tool("cherry_flow_card", #"{"card":"Bbbb2222"}"#)
        #expect(!card.1 && card.0.contains("CF-2") && card.0.contains("Needs Sergio") && card.0.contains("Verifier run failed"))
        let answered = try tool("cherry_flow_answer", #"{"card":"CF-2","agent":"root"}"#)
        #expect(!answered.1 && answered.0.contains("Retry from where you stopped."))
        let again = try tool("cherry_flow_answer", #"{"card":"CF-2","agent":"root"}"#)
        #expect(again.1)
        let missing = try tool("cherry_flow_card", #"{}"#)
        #expect(missing.1 && missing.0.contains("card"))
        let unknown = try rpc(server, #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"cherry_flow_merge","arguments":{}}}"#)
        #expect(text(unknown).1 || unknown?["error"] != nil)
        let down = text(try rpc(MCPServer(call: { _, _, _ in nil }), #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cherry_flow_board","arguments":{}}}"#))
        #expect(down.1 && down.0.contains("CherryAgent is not running"))
    }

    @Test("M4 the board reads as lines, Needs Sergio first, done cards counted") func board() throws {
        let (_, call) = try agent()
        let server = MCPServer(call: call)
        let all = text(try rpc(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cherry_flow_board","arguments":{}}}"#)).0
        let lines = all.split(separator: "\n").map(String.init)
        #expect(lines.first?.hasPrefix("Needs Sergio") == true)
        #expect(lines.contains { $0.contains("CF-2") && $0.contains("[Shop] Asking") })
        #expect(lines.contains { $0.contains("CF-1") && $0.contains("[Shop] Ready one") })
        #expect(!all.contains("[Shop] Shipped") && all.contains("Done: 1"))
        let done = text(try rpc(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cherry_flow_board","arguments":{"list":"Done"}}}"#)).0
        #expect(done.contains("[Shop] Shipped") && !done.contains("[Shop] Asking"))
        let since = text(try rpc(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cherry_flow_done_since","arguments":{"since":"2026-01-01T00:00:00Z"}}}"#))
        #expect(!since.1 && since.0.contains("No card reached Done"))
    }

    @Test("M5 the command line makes the same requests") func commandLine() throws {
        let (_, call) = try agent()
        let board = runCommand(["board", "--list", "Needs Sergio"], call: call, readFile: { _ in nil })
        #expect(board.code == 0 && board.output.contains("CF-2"))
        let made = runCommand(["create", "--list", "To Do", "--title", "[Shop] Add a field", "--agent", "Claude", "--desc-file", "x.md"], call: call,
                              readFile: { _ in "Repo: acme/shop\nDepends on: none\n## Acceptance criteria\n- tests pass" })
        #expect(made.code == 0 && made.output.contains("CF-4"))
        let refused = runCommand(["answer", "CF-1", "--agent", "Claude"], call: call, readFile: { _ in nil })
        #expect(refused.code == 1 && !refused.output.isEmpty)
        #expect(runCommand(["create", "--title", "x"], call: call, readFile: { _ in nil }).code == 2)
        #expect(runCommand(["card"], call: { _, _, _ in nil }, readFile: { _ in nil }).code == 2)
        #expect(runCommand(["card", "CF-1"], call: { _, _, _ in nil }, readFile: { _ in nil }).output.contains("CherryAgent is not running"))
    }

    @Test("M6 agentRequest talks HTTP on the socket") func socket() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-\(UUID().uuidString.prefix(8))")
        let path = dir.appendingPathComponent("a.sock").path
        let (store, _) = try agent()
        let server = try AgentServer(socket: path, router: Router(store: store, dispatcher: { nil }))
        let thread = Thread { for _ in 0..<2 { server.serveOne() } }
        thread.start()
        let health = agentRequest(socket: path, method: "GET", target: "/health", body: nil)
        #expect(health?.status == 200 && String(decoding: health?.data ?? Data(), as: UTF8.self).contains("true"))
        let task = agentRequest(socket: path, method: "POST", target: "/agent/tasks", body: Data(#"{"list":"Backlog","title":"Via socket","agent":"Claude"}"#.utf8))
        #expect(task?.status == 200 && String(decoding: task?.data ?? Data(), as: UTF8.self).contains("CF-4"))
        server.close()
        #expect(agentRequest(socket: path, method: "GET", target: "/health", body: nil) == nil)
    }
    @Test("T41 discover and stateless calls") func discoverAndStateless() throws {
        let server = MCPServer(call: { _, _, _ in nil })
        let found = try rpc(server, #"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{}}"#)
        let result = found?["result"] as? [String: Any]
        let versions = result?["supportedVersions"] as? [String] ?? []
        #expect(versions.contains("2026-07-28") && versions.contains("2025-11-25"))
        let info = (result?["_meta"] as? [String: Any])?["io.modelcontextprotocol/serverInfo"] as? [String: Any]
        #expect(info?["name"] as? String == "cherry-flow" && (result?["capabilities"] as? [String: Any])?["tools"] != nil)
        #expect(result?["resultType"] as? String == "complete" && result?["ttlMs"] as? Int == 3_600_000 && result?["cacheScope"] as? String == "public")
        let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}"#
        let list = try rpc(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{\#(meta)}}"#)
        let listed = list?["result"] as? [String: Any]
        #expect(listed?["resultType"] as? String == "complete" && listed?["ttlMs"] as? Int == 300_000 && listed?["cacheScope"] as? String == "public")
        let names = (listed?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(names == ["cherry_flow_board", "cherry_flow_card", "cherry_flow_create_task", "cherry_flow_answer", "cherry_flow_done_since"])
        let called = try rpc(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cherry_flow_board","arguments":{},\#(meta)}}"#)
        #expect((called?["result"] as? [String: Any])?["resultType"] as? String == "complete")
        #expect(text(called).1 && text(called).0.contains("CherryAgent is not running"))
        // Modern requests get protocol errors for a bad tool name or arguments, and no ping.
        let unknown = try rpc(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"cherry_flow_merge","arguments":{},\#(meta)}}"#)
        #expect((unknown?["error"] as? [String: Any])?["code"] as? Int == -32602 && unknown?["result"] == nil)
        let badArgs = try rpc(server, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"cherry_flow_board","arguments":[],\#(meta)}}"#)
        #expect((badArgs?["error"] as? [String: Any])?["code"] as? Int == -32602 && badArgs?["result"] == nil)
        let ping = try rpc(server, #"{"jsonrpc":"2.0","id":6,"method":"ping","params":{\#(meta)}}"#)
        #expect((ping?["error"] as? [String: Any])?["code"] as? Int == -32601)
        #expect((try rpc(server, #"{"jsonrpc":"2.0","id":7,"method":"ping"}"#))?["result"] != nil)
    }

    @Test("T42 unknown version is refused") func unknownVersion() throws {
        let server = MCPServer(call: { _, _, _ in nil })
        let reply = try rpc(server, #"{"jsonrpc":"2.0","id":7,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"1999-01-01"}}}"#)
        let error = reply?["error"] as? [String: Any]
        #expect(reply?["id"] as? Int == 7 && reply?["result"] == nil)
        #expect(error?["code"] as? Int == -32022)
        let supported = (error?["data"] as? [String: Any])?["supported"] as? [String] ?? []
        #expect(supported.contains("2026-07-28") && supported.contains("2025-11-25"))
        #expect((error?["data"] as? [String: Any])?["requested"] as? String == "1999-01-01")
        let listed = parseMachineReadLines(fixture: "MCP")
        #expect(listed.contains(error?["message"] as? String ?? "-"))
    }

    @Test("CF-366 the help names any MCP client and is listed as machine-read") func usageText() throws {
        let line = "cherry-flow mcp            (MCP server on stdin and stdout, for any MCP client such as Claude Code or Codex)"
        let usage = runCommand([], call: { _, _, _ in nil }, readFile: { _ in nil })
        #expect(usage.code == 2 && usage.output.contains(line) && !usage.output.lowercased().contains("openbot"))
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CherryCoreTests/Fixtures/machine-read/MCP.txt")
        let listed = try String(contentsOf: fixture, encoding: .utf8)
        #expect(listed.contains(line + " # CLI usage text printed by cherry-flow, read by agents"))
    }
}

/// The strings listed in one machine-read fixture, reason cut off.
private func parseMachineReadLines(fixture: String) -> [String] {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("CherryCoreTests/Fixtures/machine-read/\(fixture).txt")
    let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").filter { !$0.hasPrefix("#") }.compactMap { line in
        line.range(of: " # ", options: .backwards).map { String(line[..<$0.lowerBound]) }
    }
}
