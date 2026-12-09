import Foundation

/// One request to CherryAgent: method, path with query, JSON body. Nil when nothing answers.
public typealias AgentCall = (_ method: String, _ target: String, _ body: Data?) -> (status: Int, data: Data)?

public struct MCPServer {
    public init(call: @escaping AgentCall) {}
    public func handle(_ line: Data) -> Data? { nil }
}

public func runCommand(_ args: [String], call: AgentCall, readFile: (String) -> String?) -> (code: Int32, output: String) { (9, "") }

public func agentRequest(socket: String, method: String, target: String, body: Data?) -> (status: Int, data: Data)? { nil }
