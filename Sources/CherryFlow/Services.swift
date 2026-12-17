import CherryCore
import Foundation

struct Problem: Error, CustomStringConvertible { var description: String }

/// Runs a command without a shell. `input` goes to its standard input, so secrets stay out of the process list.
func run(_ path: String, _ arguments: [String], input: String? = nil) async throws -> String {
    try await Task.detached {
        let process = Process(), out = Pipe(), inPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = inPipe
        try process.run()
        if let input { inPipe.fileHandleForWriting.write(Data(input.utf8)) }
        try inPipe.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Problem(description: String(localized: "\((path as NSString).lastPathComponent) failed", table: "AppMessages", bundle: .cherry)) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }.value
}

/// The same `security` tool the dispatcher uses, so a rebuilt app does not ask for permission each time.
enum Keychain {
    private static let tool = "/usr/bin/security"

    static func read(service: String, account: String) async throws -> String {
        do { return try await run(tool, ["find-generic-password", "-s", service, "-a", account, "-w"]) }
        catch { throw Problem(description: String(localized: "Keychain item \(service)/\(account) was not found", table: "AppMessages", bundle: .cherry)) }
    }

    static func save(service: String, account: String, secret: String) async throws {
        guard secret.allSatisfy({ $0.isASCII && !$0.isWhitespace && $0 != "\"" && $0 != "\\" && $0 != "'" }) else { throw Problem(description: String(localized: "The token has unexpected characters", table: "AppMessages", bundle: .cherry)) }
        _ = try await run(tool, ["-i"], input: "add-generic-password -U -s \(service) -a \(account) -w \(secret)\n")
        guard try await read(service: service, account: account) == secret else { throw Problem(description: String(localized: "The token could not be saved", table: "AppMessages", bundle: .cherry)) }
    }
}

enum Web {
    private static let session = URLSession(configuration: .ephemeral)
    /// Set from the dispatcher's config.json. On Cherry Flow, Trello's requests go to CherryAgent's socket instead.
    nonisolated(unsafe) static var store = CardStore.trello

    /// CF-376: told when AgentWriteGate refused a write, so the app shows why. Set once at launch.
    nonisolated(unsafe) static var onRefused: (@MainActor (AgentVersionState) -> Void)?

    /// One request to CherryAgent through AgentWriteGate. A refused write comes back as `agentWriteRefusedStatus` with `{"error": …}`.
    static func agent(socket: String, _ route: AgentRequest) async -> (status: Int?, data: Data) {
        let reply = await Task.detached { AgentWriteGate(socket: socket).send(route) }.value
        switch reply {
        case .answered(let status, let data): return (status, data)
        case .silent: return (nil, Data())
        case .refused(let state, let text):
            if let tell = onRefused { await MainActor.run { tell(state) } }
            return (agentWriteRefusedStatus, (try? JSONSerialization.data(withJSONObject: ["error": text])) ?? Data())
        }
    }

    /// Status is nil when nothing answered. `store` is read when the call is made, so a caller can pin the board it checked against.
    static func load(_ request: URLRequest, store: CardStore = Web.store) async -> (status: Int?, data: Data) {
        if let route = agentRoute(request) {
            if case .cherry(let socket) = store {
                return await agent(socket: socket, route)
            }
            if request.url?.host != "api.trello.com" { return (nil, Data()) } // moving, creating and free comments never leave this Mac
        }
        var request = request
        request.timeoutInterval = 20
        guard let (data, response) = try? await session.data(for: request) else { return (nil, Data()) }
        return ((response as? HTTPURLResponse)?.statusCode, data)
    }
}

/// The part of the dispatcher's files that says what it is waiting for.
func readDispatcherState(_ folder: String) throws -> DispatcherData {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("state.json")) else { throw Problem(description: String(localized: "The dispatcher folder could not be read", table: "AppMessages", bundle: .cherry)) }
    guard let cards = try? loadState(data), let readiness = try? loadReadiness(data) else { throw Problem(description: String(localized: "state.json could not be understood", table: "AppMessages", bundle: .cherry)) }
    return DispatcherData(cards: cards, readiness: readiness)
}

/// T3 Code on this Mac, read-only.
enum T3 {
    private static let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3")

    static func runtime() -> Data? {
        ["userdata", "dev"].lazy.compactMap { try? Data(contentsOf: home.appendingPathComponent("\($0)/server-runtime.json")) }.first
    }

    static func issueToken() async throws -> String {
        let tool = home.appendingPathComponent("bin/t3").path
        guard FileManager.default.isExecutableFile(atPath: tool) else { throw Problem(description: String(localized: "The t3 command was not found in ~/.t3/bin", table: "AppMessages", bundle: .cherry)) }
        let token = try await run(tool, ["auth", "session", "issue", "--scope", "orchestration:read", "--ttl", "90d", "--label", "cherry-flow", "--subject", "cherry-flow", "--token-only"])
        guard !token.isEmpty else { throw Problem(description: String(localized: "T3 did not return a token", table: "AppMessages", bundle: .cherry)) }
        return token
    }
}
