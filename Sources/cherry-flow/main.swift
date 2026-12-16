// cherry-flow: Cherry Flow for agents. `cherry-flow mcp` is an MCP server on stdio; the other commands are the same tools from a shell.
// It reaches only CherryAgent's agent routes. See specs/step-3d-mcp.md.
import CherryCore
import CherryStore
import Foundation

let env = ProcessInfo.processInfo.environment
let home = env["HOME"] ?? NSHomeDirectory()
var args = Array(CommandLine.arguments.dropFirst())
var socket = env["CHERRY_FLOW_SOCKET"] ?? home + "/Library/Application Support/Cherry Flow/agent.sock"
// `run` reads the Keychain on CherryAgent's word, so it takes no --socket, and then `run --socket …` is wrong use (2).
// `credentials` never reaches CherryAgent, so its arguments are left as given.
if args.first != "run", args.first != "credentials", let i = args.firstIndex(of: "--socket"), i + 1 < args.count { socket = args[i + 1]; args.removeSubrange(i...(i + 1)) }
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

if args.first == "credentials" {
    #if canImport(Security)
    // The value comes only on stdin, never in argv where `ps` shows it. Arguments are checked first, and only a valid
    // `set` reads stdin, so wrong use and the other subcommands never wait for input.
    let result: (code: Int32, output: String)
    if let problem = credentialsUsageProblem(args) {
        result = problem
    } else {
        let input = args[1] == "set" ? FileHandle.standardInput.readDataToEndOfFile() : Data()
        result = runCredentialsCommand(args, stdin: input, vault: KeychainCredentialVault())
    }
    #else
    let result: (code: Int32, output: String) = (2, "cherry-flow credentials needs the macOS Keychain.")
    #endif
    FileHandle(fileDescriptor: result.code == 0 ? 1 : 2).write(Data((result.output.isEmpty ? "" : result.output + "\n").utf8))
    exit(result.code)
}

if args.first == "run" {
    #if canImport(Security)
    // The caller's HOME, CHERRY_FLOW_SOCKET and --socket are ignored here: the card and the names index must come from the
    // user's own CherryAgent and support folder, found through the account's home in the user database.
    let owner = getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } } ?? NSHomeDirectory()
    let ownerHome = URL(fileURLWithPath: owner)
    let agentSocket = ownerHome.appendingPathComponent("Library/Application Support/Cherry Flow/agent.sock").path
    let trusted: AgentCall = { method, target, body in agentRequest(socket: agentSocket, method: method, target: target, body: body) }
    let index = CredentialIndex(url: credentialIndexURL(home: ownerHome))
    let code = runCredentialCommand(args, call: trusted, vault: KeychainCredentialVault(), index: index, baseEnv: env, spawner: ProcessMaskedSpawner(),
                                    stdout: { FileHandle.standardOutput.write($0) }, stderr: { FileHandle.standardError.write($0) })
    exit(code)
    #else
    FileHandle.standardError.write(Data("cherry-flow run needs the macOS Keychain.\n".utf8))
    exit(2)
    #endif
}

let result = runCommand(args, call: call, readFile: { try? String(contentsOfFile: $0, encoding: .utf8) })
FileHandle(fileDescriptor: result.code == 0 ? 1 : 2).write(Data((result.output + "\n").utf8))
exit(result.code)
