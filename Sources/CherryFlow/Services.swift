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
        guard process.terminationStatus == 0 else { throw Problem(description: "\((path as NSString).lastPathComponent) failed") }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }.value
}

/// The same `security` tool the dispatcher uses, so a rebuilt app does not ask for permission each time.
enum Keychain {
    private static let tool = "/usr/bin/security"

    static func read(service: String, account: String) async throws -> String {
        do { return try await run(tool, ["find-generic-password", "-s", service, "-a", account, "-w"]) }
        catch { throw Problem(description: "Keychain item \(service)/\(account) was not found") }
    }

    static func save(service: String, account: String, secret: String) async throws {
        guard secret.allSatisfy({ $0.isASCII && !$0.isWhitespace && $0 != "\"" && $0 != "\\" && $0 != "'" }) else { throw Problem(description: "The token has unexpected characters") }
        _ = try await run(tool, ["-i"], input: "add-generic-password -U -s \(service) -a \(account) -w \(secret)\n")
        guard try await read(service: service, account: account) == secret else { throw Problem(description: "The token could not be saved") }
    }
}

enum Web {
    private static let session = URLSession(configuration: .ephemeral)

    /// Status is nil when nothing answered.
    static func load(_ request: URLRequest) async -> (status: Int?, data: Data) {
        var request = request
        request.timeoutInterval = 20
        guard let (data, response) = try? await session.data(for: request) else { return (nil, Data()) }
        return ((response as? HTTPURLResponse)?.statusCode, data)
    }
}

/// The part of the dispatcher's files that says what it is waiting for.
func readDispatcherState(_ folder: String) throws -> DispatcherData {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("state.json")) else { throw Problem(description: "The dispatcher folder could not be read") }
    guard let cards = try? loadState(data), let readiness = try? loadReadiness(data) else { throw Problem(description: "state.json could not be understood") }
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
        guard FileManager.default.isExecutableFile(atPath: tool) else { throw Problem(description: "The t3 command was not found in ~/.t3/bin") }
        let token = try await run(tool, ["auth", "session", "issue", "--scope", "orchestration:read", "--ttl", "90d", "--label", "cherry-flow", "--subject", "cherry-flow", "--token-only"])
        guard !token.isEmpty else { throw Problem(description: "T3 did not return a token") }
        return token
    }
}
