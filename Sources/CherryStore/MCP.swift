import Foundation
import CherryCore

/// One request to CherryAgent: method, path with query, JSON body. Nil when nothing answers.
public typealias AgentCall = (_ method: String, _ target: String, _ body: Data?) -> (status: Int, data: Data)?

let notRunning = "CherryAgent is not running, so Cherry Flow can't be reached. Ask Sergio to check it."

/// What a tool or command gives back: text to show, and whether it is a refusal.
struct ToolOutcome { var text: String; var isError: Bool }

/// The five things an agent may do. Each is one request to CherryAgent's agent routes.
enum Tools {
    static var list: [[String: Any]] { [
        tool("cherry_flow_board", "Read Cherry Flow's board: one line per open card with its CF id, list and title, Needs Sergio first. Done and Discarded are only counted unless you name that list. Reads only.",
             ["list": text("Optional: only this list, e.g. \"Needs Sergio\", \"To Do\", \"Done\".")], required: []),
        tool("cherry_flow_card", "Read one card: its CF id, the dispatcher's short id, list, title, whether it is archived, and the dispatcher's latest question on it. Reads only.",
             ["card": text("The card's CF id (CF-12), or its old Trello short id.")], required: ["card"]),
        tool("cherry_flow_create_task", "Create a task in To Do or Backlog, never anywhere else. To Do needs a full card contract: a [Project] title, a Repo: line, a Depends on: line (or Depends on: none) naming real cards, an ## Acceptance criteria section, at most 8,000 characters. Backlog takes anything. If something is missing you get the reason; fix it and call again.",
             ["list": text("\"To Do\" or \"Backlog\"."), "title": text("The card title, e.g. \"[Shop] Add the field\"."), "description": text("The card contract."), "agent": text("Your agent name, as Sergio knows it.")],
             required: ["list", "title", "description", "agent"]),
        tool("cherry_flow_answer", "Answer the dispatcher's open question on a card, only when it asks to retry a failed agent, check again or keep waiting. Cherry Flow writes the dispatcher's own recommended reply, signed as you; you can't choose the words. Anything else (merging, production, access, money, product or technical choices) stays with Sergio and is refused.",
             ["card": text("The card's CF id or old short id."), "agent": text("Your agent name.")], required: ["card", "agent"]),
        tool("cherry_flow_done_since", "List the cards that reached Done after a moment, for a summary. Reads only.",
             ["since": text("An ISO 8601 date and time, e.g. 2026-12-10T10:30:00Z.")], required: ["since"]),
    ] }

    private static func text(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
    private static func tool(_ name: String, _ description: String, _ props: [String: Any], required: [String]) -> [String: Any] {
        ["name": name, "description": description, "inputSchema": ["type": "object", "properties": props, "required": required, "additionalProperties": false]]
    }

    static func run(_ name: String, _ args: [String: Any], _ call: AgentCall) -> ToolOutcome {
        func arg(_ k: String) -> String? { (args[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        func need(_ keys: String...) -> ToolOutcome? {
            let missing = keys.filter { arg($0) == nil }
            return missing.isEmpty ? nil : ToolOutcome(text: "Missing: \(missing.joined(separator: ", ")).", isError: true)
        }
        switch name {
        case "cherry_flow_board":
            return board(only: arg("list"), call)
        case "cherry_flow_card":
            if let m = need("card") { return m }
            return request(call, "GET", "/agent/cards/\(escape(arg("card")!))", nil) { o in
                var lines = ["\(o["id"] ?? "") (dispatcher id \(o["shortLink"] ?? "")), \(o["list"] ?? "")\((o["closed"] as? Bool) == true ? ", archived" : ""): \(o["name"] ?? "")"]
                if let ask = o["ask"] as? String { lines.append("Latest question from the dispatcher (\(o["askedAt"] ?? "")):\n\(ask)") } else { lines.append("No question from the dispatcher.") }
                return lines.joined(separator: "\n")
            }
        case "cherry_flow_create_task":
            if let m = need("list", "title", "agent") { return m }
            let body: [String: Any] = ["list": arg("list")!, "title": arg("title")!, "desc": (args["description"] as? String) ?? "", "agent": arg("agent")!]
            return request(call, "POST", "/agent/tasks", body) { o in "Created \(o["id"] ?? "") in \(arg("list")!)." }
        case "cherry_flow_answer":
            if let m = need("card", "agent") { return m }
            return request(call, "POST", "/agent/answer", ["card": arg("card")!, "agent": arg("agent")!]) { o in "Answered \(o["card"] ?? "") with: \(o["reply"] ?? "")" }
        case "cherry_flow_done_since":
            if let m = need("since") { return m }
            return doneSince(arg("since")!, call)
        default:
            return ToolOutcome(text: "There is no tool called \(name).", isError: true)
        }
    }

    static func request(_ call: AgentCall, _ method: String, _ target: String, _ body: [String: Any]?, _ ok: ([String: Any]) -> String) -> ToolOutcome {
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        guard let r = call(method, target, data) else { return ToolOutcome(text: notRunning, isError: true) }
        let object = (try? JSONSerialization.jsonObject(with: r.data) as? [String: Any]) ?? [:]
        guard r.status == 200 else { return ToolOutcome(text: object["error"] as? String ?? "Cherry Flow refused it (HTTP \(r.status)).", isError: true) }
        return ToolOutcome(text: ok(object), isError: false)
    }

    static func board(only: String?, _ call: AgentCall) -> ToolOutcome {
        guard let r = call("GET", "/1/boards/cherryflow/lists", nil) else { return ToolOutcome(text: notRunning, isError: true) }
        guard r.status == 200, let lists = try? JSONSerialization.jsonObject(with: r.data) as? [[String: Any]] else { return ToolOutcome(text: "Cherry Flow did not send the board (HTTP \(r.status)).", isError: true) }
        func name(_ l: [String: Any]) -> String { l["name"] as? String ?? "" }
        let quiet: Set<String> = ["Done", "Discarded"]
        var ordered = lists.filter { name($0) == "Needs Sergio" } + lists.filter { name($0) != "Needs Sergio" }
        if let only { ordered = ordered.filter { name($0).caseInsensitiveCompare(only) == .orderedSame } }
        if ordered.isEmpty { return ToolOutcome(text: "There is no list called \(only ?? "").", isError: true) }
        var lines: [String] = [], counts: [String] = []
        for l in ordered {
            let cards = l["cards"] as? [[String: Any]] ?? []
            if only == nil, quiet.contains(name(l)) { counts.append("\(name(l)): \(cards.count)"); continue }
            for c in cards { lines.append("\(name(l))\t\(c["id"] ?? "")\t\(c["name"] ?? "")") }
            if cards.isEmpty, only != nil { lines.append("\(name(l)) is empty.") }
        }
        if !counts.isEmpty { lines.append(counts.joined(separator: " · ")) }
        return ToolOutcome(text: lines.joined(separator: "\n"), isError: false)
    }

    static func doneSince(_ since: String, _ call: AgentCall) -> ToolOutcome {
        guard let r = call("GET", "/changes?since=\(escape(since))", nil) else { return ToolOutcome(text: notRunning, isError: true) }
        guard r.status == 200, let rows = try? JSONSerialization.jsonObject(with: r.data) as? [[String: Any]] else {
            let object = (try? JSONSerialization.jsonObject(with: r.data) as? [String: Any]) ?? [:]
            return ToolOutcome(text: object["error"] as? String ?? "Cherry Flow refused it (HTTP \(r.status)).", isError: true)
        }
        var seen: [String] = []
        for row in rows where row["kind"] as? String == "move" && row["detail"] as? String == "to Done" {
            if let card = row["card"] as? String, !seen.contains(card) { seen.append(card) }
        }
        if seen.isEmpty { return ToolOutcome(text: "No card reached Done since \(since).", isError: false) }
        let lines = seen.map { card -> String in
            let o = call("GET", "/agent/cards/\(card)", nil).flatMap { try? JSONSerialization.jsonObject(with: $0.data) as? [String: Any] } ?? [:]
            return "\(card)\t\(o["name"] ?? "")"
        }
        return ToolOutcome(text: lines.joined(separator: "\n"), isError: false)
    }

    static func escape(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? s }
}

extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

/// MCP over stdio: one JSON-RPC message per line in, one per line out.
public struct MCPServer {
    let call: AgentCall
    /// Versions a client may ask for in initialize; the first is the answer to a version we don't know.
    static let versions = ["2025-06-18", "2025-11-25", "2025-03-26", "2024-11-05"]
    /// Versions a client may name per request in `_meta`, with no initialize first (2026-07-28 and later).
    static let supportedVersions = ["2026-07-28", "2025-11-25"]
    static let versionKey = "io.modelcontextprotocol/protocolVersion"
    static var capabilities: [String: Any] { ["tools": ["listChanged": false]] }
    static var serverInfo: [String: Any] { ["name": "cherry-flow", "version": "1"] }
    static let instructions = "Cherry Flow holds Sergio's tasks. You may read the board and cards, create tasks in To Do or Backlog, and answer only a retry or a wait."

    public init(call: @escaping AgentCall) { self.call = call }

    /// The reply to one message, or nil for a notification.
    public func handle(_ line: Data) -> Data? {
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return reply(id: NSNull(), error: (-32700, "Parse error")) }
        guard let method = message["method"] as? String else { return reply(id: message["id"] ?? NSNull(), error: (-32600, "Invalid request")) }
        guard let id = message["id"] else { return nil } // a notification
        let params = message["params"] as? [String: Any] ?? [:]
        // A 2026-07-28 client names its version on each request and never calls initialize, so the reply keeps no state.
        let perRequest = (params["_meta"] as? [String: Any])?[MCPServer.versionKey] as? String
        if let perRequest, !MCPServer.supportedVersions.contains(perRequest) {
            return reply(id: id, error: (-32022, "Unsupported protocol version"), data: ["supported": MCPServer.supportedVersions, "requested": perRequest])
        }
        // server/discover only exists in 2026-07-28, so it always answers in that shape.
        let modern = perRequest == "2026-07-28" || method == "server/discover"
        func answer(_ result: [String: Any], ttlMs: Int? = nil) -> Data? {
            var result = result
            if modern {
                result["resultType"] = "complete"
                result["_meta"] = ["io.modelcontextprotocol/serverInfo": MCPServer.serverInfo]
                // Lists and discovery must carry cache hints; the tool list is the same for every client.
                if let ttlMs { result["ttlMs"] = ttlMs; result["cacheScope"] = "public" }
            }
            return reply(id: id, result: result)
        }
        switch method {
        case "server/discover":
            return answer(["supportedVersions": MCPServer.supportedVersions, "capabilities": MCPServer.capabilities,
                           "instructions": MCPServer.instructions], ttlMs: 3_600_000)
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            return reply(id: id, result: ["protocolVersion": MCPServer.versions.contains(asked) ? asked : MCPServer.versions[0], "capabilities": MCPServer.capabilities,
                                          "serverInfo": MCPServer.serverInfo, "instructions": MCPServer.instructions])
        case "ping" where !modern: return answer([:]) // removed in 2026-07-28
        case "tools/list": return answer(["tools": Tools.list], ttlMs: 300_000)
        case "tools/call":
            guard let name = params["name"] as? String else { return reply(id: id, error: (-32602, "tools/call needs a name")) }
            if modern {
                guard Tools.list.contains(where: { $0["name"] as? String == name }) else { return reply(id: id, error: (-32602, "Unknown tool: \(name)")) }
                if let given = params["arguments"], !(given is [String: Any]) {
                    return reply(id: id, error: (-32602, "Invalid params for tools/call: 'arguments' must be an object"))
                }
            }
            let outcome = Tools.run(name, params["arguments"] as? [String: Any] ?? [:], call)
            return answer(["content": [["type": "text", "text": outcome.text]], "isError": outcome.isError])
        default: return reply(id: id, error: (-32601, "Method not found: \(method)"))
        }
    }

    private func reply(id: Any, result: [String: Any]) -> Data? { encode(["jsonrpc": "2.0", "id": id, "result": result]) }
    private func reply(id: Any, error: (Int, String), data: [String: Any]? = nil) -> Data? {
        var body: [String: Any] = ["code": error.0, "message": error.1]
        if let data { body["data"] = data }
        return encode(["jsonrpc": "2.0", "id": id, "error": body])
    }
    private func encode(_ o: [String: Any]) -> Data? { try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]) }
}

/// The same five things from a shell. Exit 0 done, 1 refused, 2 wrong use.
public func runCommand(_ args: [String], call: AgentCall, readFile: (String) -> String?) -> (code: Int32, output: String) {
    let usage = """
    cherry-flow board [--list NAME]
    cherry-flow card ID
    cherry-flow create --list "To Do"|Backlog --title TITLE --agent NAME [--desc-file FILE]
    cherry-flow answer ID --agent NAME
    cherry-flow done-since ISO_DATE
    \(cloneUsage)
    \(agentSessionUsage)
    cherry-flow mcp            (MCP server on stdin and stdout, for any MCP client such as Claude Code or Codex)
    """
    func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    let positional = args.dropFirst().first { !$0.hasPrefix("--") && !(args.firstIndex(of: $0).map { $0 > 0 && args[$0 - 1].hasPrefix("--") } ?? false) }
    var tool: String, input: [String: Any] = [:]
    switch args.first {
    case "help", "--help", "-h": return (0, usage)
    case "board": tool = "cherry_flow_board"; if let l = option("--list") { input["list"] = l }
    case "card": guard let id = positional else { return (2, usage) }; tool = "cherry_flow_card"; input["card"] = id
    case "create":
        guard let list = option("--list"), let title = option("--title"), let agent = option("--agent") else { return (2, usage) }
        var desc = ""
        if let file = option("--desc-file") { guard let text = readFile(file) else { return (2, "Could not read \(file).") }; desc = text }
        tool = "cherry_flow_create_task"; input = ["list": list, "title": title, "agent": agent, "description": desc]
    case "answer": guard let id = positional, let agent = option("--agent") else { return (2, usage) }; tool = "cherry_flow_answer"; input = ["card": id, "agent": agent]
    case "done-since": guard let since = positional else { return (2, usage) }; tool = "cherry_flow_done_since"; input["since"] = since
    default: return (2, usage)
    }
    let outcome = Tools.run(tool, input, call)
    return (outcome.isError ? 1 : 0, outcome.text)
}

/// One request to CherryAgent's agent routes, with a JSON body. Nil when nothing answers there.
public func agentRequest(socket path: String, method: String, target: String, body: Data?) -> (status: Int, data: Data)? {
    agentHTTP(socket: path, method: method, target: target, headers: body == nil ? ["Accept": "application/json"] : ["Accept": "application/json", "Content-Type": "application/json"], body: body)
}
