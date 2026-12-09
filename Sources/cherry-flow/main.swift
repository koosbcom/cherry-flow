// cherry-flow: Cherry Flow for agents. `cherry-flow mcp` is an MCP server on stdio; the other commands are the same tools from a shell.
// It reaches only CherryAgent's agent routes. See specs/step-3d-mcp.md.
import CherryStore
import Foundation

let env = ProcessInfo.processInfo.environment
let home = env["HOME"] ?? NSHomeDirectory()
var args = Array(CommandLine.arguments.dropFirst())
var socket = env["CHERRY_FLOW_SOCKET"] ?? home + "/Library/Application Support/Cherry Flow/agent.sock"
if let i = args.firstIndex(of: "--socket"), i + 1 < args.count { socket = args[i + 1]; args.removeSubrange(i...(i + 1)) }
let path = socket
let call: AgentCall = { method, target, body in agentRequest(socket: path, method: method, target: target, body: body) }

if args.first == "mcp" {
    let server = MCPServer(call: call)
    while let line = readLine(strippingNewline: true) {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty, let reply = server.handle(Data(line.utf8)) else { continue }
        FileHandle.standardOutput.write(reply + Data("\n".utf8))
    }
    exit(0)
}

let result = runCommand(args, call: call, readFile: { try? String(contentsOfFile: $0, encoding: .utf8) })
FileHandle(fileDescriptor: result.code == 0 ? 1 : 2).write(Data((result.output + "\n").utf8))
exit(result.code)
