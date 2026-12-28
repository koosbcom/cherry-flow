// cherry-flow: Cherry Flow for agents. `cherry-flow mcp` is an MCP server on stdio; the other commands are the same tools from a shell.
// It reaches only CherryAgent's agent routes. See specs/step-3d-mcp.md.
import CherryCore
import CherryStore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

let env = ProcessInfo.processInfo.environment
let home = env["HOME"] ?? NSHomeDirectory()
var args = Array(CommandLine.arguments.dropFirst())

if args.first == "clone" {
    let result = runCloneCommand(args)
    let output = result.code == 2 ? FileHandle.standardError : FileHandle.standardOutput
    output.write(Data((result.output + "\n").utf8))
    exit(result.code)
}

// `env setup` deploys the test link's shared stacks with the aws CLI; the kit ships in the app's Resources/kits/test-link.
// `env deploy|extend|redeploy|delete|status` run one test link (CherryCore's TestLinkCloud, the same code the app calls).
if args.first == "env" {
    let contents = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
    var awsEnvironment = env
    awsEnvironment["AWS_PAGER"] = ""
    // deploy fetches the pinned commits with git: never wait on a password prompt.
    awsEnvironment["GIT_TERMINAL_PROMPT"] = "0"
    let result = runEnvCommand(args, runner: ProcessRunner(environment: awsEnvironment),
                               support: URL(fileURLWithPath: home + "/Library/Application Support/Cherry Flow", isDirectory: true),
                               bundledKit: contents?.appendingPathComponent("Resources/kits/test-link", isDirectory: true))
    let output = result.code == 2 ? FileHandle.standardError : FileHandle.standardOutput
    output.write(Data((result.output + "\n").utf8))
    exit(result.code)
}

var socket = env["CHERRY_FLOW_SOCKET"] ?? home + "/Library/Application Support/Cherry Flow/agent.sock"
// `run` reads the Keychain on CherryAgent's word, so it takes no --socket, and then `run --socket …` is wrong use (2);
// it follows CHERRY_FLOW_SOCKET only without the Keychain.
// `credentials` and `release` never reach CherryAgent, so their arguments are left as given (`release --socket …` is wrong use).
var socketGiven = false
if args.first != "run", args.first != "credentials", args.first != "release", let i = args.firstIndex(of: "--socket"), i + 1 < args.count { socket = args[i + 1]; args.removeSubrange(i...(i + 1)); socketGiven = true }
let path = socket
let call: AgentCall = { method, target, body in agentRequest(socket: path, method: method, target: target, body: body) }

if args.first == "agent" {
    let result = runAgentSessionCommand(args, call: call, readFile: { try? String(contentsOfFile: $0, encoding: .utf8) })
    FileHandle.standardOutput.write(Data((result.output + "\n").utf8))
    exit(result.code)
}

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

if args.first == "automerge" {
    // CF-391: the dispatcher asks here to merge a single PR task PR whose target is not the base; it never reaches CherryAgent.
    let ledger = FileAutomergeLedger(folder: URL(fileURLWithPath: home + "/Library/Application Support/Cherry Flow/automerge"))
    let result = runAutomergeCommand(args, runner: ProcessRunner(), ledger: ledger)
    FileHandle(fileDescriptor: result.code == 0 ? 1 : 2).write(Data((result.output + "\n").utf8))
    exit(result.code)
}

if args.first == "release" {
    // CF-411: one release per merge, published with `gh`; it never reaches CherryAgent.
    // `release` takes no --socket, before or after it: that is wrong use, and nothing runs.
    let result: (code: Int32, output: String) = socketGiven
        ? (2, releaseUsage)
        : runReleaseCommand(args, runner: ProcessRunner(), readFile: { try? String(contentsOfFile: $0, encoding: .utf8) })
    FileHandle(fileDescriptor: result.code == 0 ? 1 : 2).write(Data((result.output + "\n").utf8))
    exit(result.code)
}

if args.first == "run" {
    // --socket is wrong use (2). The card and the names index come from the user's own CherryAgent and support folder,
    // found through the account's home in the user database. A caller's CHERRY_FLOW_SOCKET (tests) is followed only with no
    // Keychain at all, so a CherryAgent the caller picked can never get a value out (see `credentialRunSource`); that path
    // needs no Security framework, so it runs on Linux too.
    let owner = getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } } ?? NSHomeDirectory()
    let source = credentialRunSource(env: env, ownerHome: URL(fileURLWithPath: owner))
    let vault: CredentialVault
    if source.keychain {
        #if canImport(Security)
        vault = KeychainCredentialVault()
        #else
        FileHandle.standardError.write(Data("cherry-flow run needs the macOS Keychain.\n".utf8))
        exit(2)
        #endif
    } else {
        vault = MemoryCredentialVault()
    }
    guard let baseEnv = credentialRunEnv(env, source: source) else {
        FileHandle.standardError.write(Data("Could not read the credential names index. Nothing ran.\n".utf8))
        exit(4)
    }
    let trusted: AgentCall = { method, target, body in agentRequest(socket: source.socket, method: method, target: target, body: body) }
    let code = runCredentialCommand(args, call: trusted, vault: vault, index: CredentialIndex(url: source.index), baseEnv: baseEnv, spawner: ProcessMaskedSpawner(),
                                    stdout: { FileHandle.standardOutput.write($0) }, stderr: { FileHandle.standardError.write($0) })
    exit(code)
}

let result = runCommand(args, call: call, readFile: { try? String(contentsOfFile: $0, encoding: .utf8) })
FileHandle(fileDescriptor: result.code == 0 ? 1 : 2).write(Data((result.output + "\n").utf8))
exit(result.code)
