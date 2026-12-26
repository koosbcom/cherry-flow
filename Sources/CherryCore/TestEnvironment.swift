import Foundation

// Phase 0 of `cherry-flow env`: the shared core the sandbox, terraform, interrupt, report and CLI cards build on.
// It reads `.cherry/environment.json` and `sandboxes.json`, keeps one record per environment on disk, and declares the
// exit codes and the runner protocol. Every error message here is read by machines, so it stays in English.

// MARK: - environment.json

/// `.cherry/environment.json` in the repo under test: which stacks to apply, in order, and where to find the URL, the
/// Lambda names and the load command.
public struct EnvironmentConfig: Codable, Equatable, Sendable {
    public struct Stack: Codable, Equatable, Sendable {
        public var name: String
        /// Relative to the repo root; never absolute and never with `..`.
        public var path: String
        public init(name: String, path: String) { self.name = name; self.path = path }
    }

    /// A stack output to read after apply.
    public struct Output: Codable, Equatable, Sendable {
        public var stack: String
        public var output: String
        public init(stack: String, output: String) { self.stack = stack; self.output = output }
    }

    public struct Load: Codable, Equatable, Sendable {
        public var command: [String]
        public var timeoutSeconds: Int
        public init(command: [String], timeoutSeconds: Int) { self.command = command; self.timeoutSeconds = timeoutSeconds }
    }

    public static let supportedVersion = 1
    public static let relativePath = ".cherry/environment.json"

    public var version: Int
    public var region: String
    public var stacks: [Stack]
    public var url: Output
    /// The output holding the list of Lambda function names.
    public var functions: Output
    public var load: Load

    public init(version: Int = EnvironmentConfig.supportedVersion, region: String, stacks: [Stack], url: Output, functions: Output, load: Load) {
        self.version = version; self.region = region; self.stacks = stacks; self.url = url; self.functions = functions; self.load = load
    }

    /// Reads and checks `<repoRoot>/.cherry/environment.json`.
    public static func load(repoRoot: URL) throws -> EnvironmentConfig {
        let file = repoRoot.appendingPathComponent(relativePath)
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw EnvironmentError("\(relativePath) not found in \(repoRoot.path).")
        }
        let data: Data
        do { data = try Data(contentsOf: file) } catch {
            throw EnvironmentError("\(relativePath) could not be read.")
        }
        return try parse(data)
    }

    /// Decodes and checks the file's bytes.
    public static func parse(_ data: Data) throws -> EnvironmentConfig {
        let config: EnvironmentConfig
        do { config = try JSONDecoder().decode(EnvironmentConfig.self, from: data) } catch let error as DecodingError {
            throw EnvironmentError("\(relativePath) is invalid: \(decodingSummary(error)).")
        } catch {
            throw EnvironmentError("\(relativePath) is not valid JSON.")
        }
        try config.validate()
        return config
    }

    /// Throws the first problem found, each with its own message.
    public func validate() throws {
        let file = Self.relativePath
        guard version == Self.supportedVersion else {
            throw EnvironmentError("\(file): version \(version) is not supported; use version \(Self.supportedVersion).")
        }
        guard !region.trimmingCharacters(in: .whitespaces).isEmpty else { throw EnvironmentError("\(file): region is empty.") }
        guard !stacks.isEmpty else { throw EnvironmentError("\(file): stacks is empty; list at least one stack.") }
        var seen = Set<String>()
        for stack in stacks {
            guard !stack.name.trimmingCharacters(in: .whitespaces).isEmpty else { throw EnvironmentError("\(file): a stack has an empty name.") }
            guard seen.insert(stack.name).inserted else { throw EnvironmentError("\(file): stack \"\(stack.name)\" is listed twice.") }
            try Self.checkStackPath(stack)
        }
        for (field, ref) in [("url", url), ("functions", functions)] {
            guard seen.contains(ref.stack) else { throw EnvironmentError("\(file): \(field).stack \"\(ref.stack)\" is not one of the stacks.") }
            guard !ref.output.trimmingCharacters(in: .whitespaces).isEmpty else { throw EnvironmentError("\(file): \(field).output is empty.") }
        }
        guard let program = load.command.first, !program.isEmpty else { throw EnvironmentError("\(file): load.command is empty.") }
        guard load.timeoutSeconds > 0 else { throw EnvironmentError("\(file): load.timeoutSeconds must be greater than 0.") }
    }

    private static func checkStackPath(_ stack: Stack) throws {
        let file = relativePath, path = stack.path
        guard !path.trimmingCharacters(in: .whitespaces).isEmpty else { throw EnvironmentError("\(file): stack \"\(stack.name)\" has an empty path.") }
        // `~` would be expanded by a shell, and a Windows drive or backslash path is never relative here.
        guard !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\\"), !(path.count > 1 && Array(path)[1] == ":") else {
            throw EnvironmentError("\(file): stack \"\(stack.name)\" path \"\(path)\" is absolute; use a path relative to the repo.")
        }
        guard !path.split(separator: "/", omittingEmptySubsequences: true).contains("..") else {
            throw EnvironmentError("\(file): stack \"\(stack.name)\" path \"\(path)\" contains \"..\"; keep it inside the repo.")
        }
    }
}

public struct EnvironmentError: Error, Equatable, CustomStringConvertible, LocalizedError {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}

/// A one-line reason for a decoding failure, naming the field.
func decodingSummary(_ error: DecodingError) -> String {
    func path(_ keys: [CodingKey]) -> String {
        keys.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".").replacingOccurrences(of: ".[", with: "[")
    }
    switch error {
    case .keyNotFound(let key, let ctx):
        let parent = path(ctx.codingPath)
        return "missing \(parent.isEmpty ? key.stringValue : parent + "." + key.stringValue)"
    case .typeMismatch(_, let ctx), .valueNotFound(_, let ctx):
        return "wrong type at \(path(ctx.codingPath).isEmpty ? "top level" : path(ctx.codingPath))"
    case .dataCorrupted(let ctx):
        return ctx.codingPath.isEmpty ? "not valid JSON" : "bad value at \(path(ctx.codingPath))"
    @unknown default:
        return "could not decode"
    }
}

// MARK: - sandboxes.json

/// An AWS account Sergio set aside for test environments.
public struct Sandbox: Codable, Equatable, Sendable {
    public var name: String
    /// Twelve digits.
    public var accountId: String
    public var awsProfile: String
    public init(name: String, accountId: String, awsProfile: String) { self.name = name; self.accountId = accountId; self.awsProfile = awsProfile }
}

/// `~/Library/Application Support/Cherry Flow/sandboxes.json`: the only accounts `env` may touch.
public struct SandboxRegistry: Codable, Equatable, Sendable {
    public var sandboxes: [Sandbox]
    public init(sandboxes: [Sandbox] = []) { self.sandboxes = sandboxes }

    public static let fileName = "sandboxes.json"

    /// The Cherry Flow folder in Application Support under `home`.
    public static func supportDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Cherry Flow", isDirectory: true)
    }

    public static func defaultURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        supportDirectory(home: home).appendingPathComponent(fileName)
    }

    /// A missing file is an empty list; a broken one is an error.
    public static func load(from file: URL) throws -> SandboxRegistry {
        guard FileManager.default.fileExists(atPath: file.path) else { return SandboxRegistry() }
        let data: Data
        do { data = try Data(contentsOf: file) } catch { throw EnvironmentError("\(fileName) could not be read.") }
        let registry: SandboxRegistry
        do { registry = try JSONDecoder().decode(SandboxRegistry.self, from: data) } catch let error as DecodingError {
            throw EnvironmentError("\(fileName) is invalid: \(decodingSummary(error)).")
        } catch {
            throw EnvironmentError("\(fileName) is not valid JSON.")
        }
        try registry.validate()
        return registry
    }

    public func validate() throws {
        var names = Set<String>()
        for sandbox in sandboxes {
            guard !sandbox.name.trimmingCharacters(in: .whitespaces).isEmpty else { throw EnvironmentError("\(Self.fileName): a sandbox has an empty name.") }
            guard names.insert(sandbox.name).inserted else { throw EnvironmentError("\(Self.fileName): sandbox \"\(sandbox.name)\" is listed twice.") }
            guard Self.isAccountID(sandbox.accountId) else {
                throw EnvironmentError("\(Self.fileName): sandbox \"\(sandbox.name)\" accountId must be 12 digits.")
            }
            guard !sandbox.awsProfile.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw EnvironmentError("\(Self.fileName): sandbox \"\(sandbox.name)\" awsProfile is empty.")
            }
        }
    }

    public func sandbox(accountId: String) -> Sandbox? { sandboxes.first { $0.accountId == accountId } }
    public func sandbox(named name: String) -> Sandbox? { sandboxes.first { $0.name == name } }

    public static func isAccountID(_ s: String) -> Bool {
        s.utf8.count == 12 && s.utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
    }
}

// MARK: - Environment record

public enum EnvironmentStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case applying, up, destroying, destroyed, leftovers
}

/// One environment, written before apply so `env down <id>` still finds its folder and account after a crash.
public struct EnvironmentRecord: Codable, Equatable, Sendable {
    /// `env-` and 8 lowercase hex characters.
    public var id: String
    public var repoRoot: String
    public var accountId: String
    public var awsProfile: String
    public var region: String
    /// The folder terraform runs in for this environment.
    public var workDir: String
    /// Stacks applied so far, in apply order; destroy walks them backwards.
    public var appliedStacks: [String]
    public var status: EnvironmentStatus
    public var createdAt: Date

    public init(id: String = EnvironmentRecord.newID(), repoRoot: String, accountId: String, awsProfile: String, region: String,
                workDir: String, appliedStacks: [String] = [], status: EnvironmentStatus = .applying, createdAt: Date = Date()) {
        self.id = id; self.repoRoot = repoRoot; self.accountId = accountId; self.awsProfile = awsProfile; self.region = region
        self.workDir = workDir; self.appliedStacks = appliedStacks; self.status = status; self.createdAt = createdAt
    }

    public static func newID() -> String {
        let hex = Array("0123456789abcdef")
        return "env-" + String((0..<8).map { _ in hex[Int.random(in: 0..<16)] })
    }

    public static func isValidID(_ id: String) -> Bool {
        guard id.hasPrefix("env-") else { return false }
        let rest = id.dropFirst(4)
        return rest.count == 8 && rest.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }
}

/// Keeps records at `<root>/environments/<id>/record.json`, where `root` is the Cherry Flow support folder.
public struct EnvironmentStore: Sendable {
    public var root: URL
    public init(root: URL) { self.root = root }

    public static let recordName = "record.json"

    public var environmentsDirectory: URL { root.appendingPathComponent("environments", isDirectory: true) }

    /// The folder for one environment; the id is checked so it can never leave `environments/`.
    public func directory(for id: String) throws -> URL {
        guard EnvironmentRecord.isValidID(id) else { throw EnvironmentError("\"\(id)\" is not an environment id (env-xxxxxxxx).") }
        return environmentsDirectory.appendingPathComponent(id, isDirectory: true)
    }

    /// Writes the record atomically, so a crash leaves either the old file or the new one.
    public func save(_ record: EnvironmentRecord) throws {
        let dir = try directory(for: record.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.encoder.encode(record).write(to: dir.appendingPathComponent(Self.recordName), options: .atomic)
    }

    public func load(id: String) throws -> EnvironmentRecord {
        let file = try directory(for: id).appendingPathComponent(Self.recordName)
        guard FileManager.default.fileExists(atPath: file.path) else { throw EnvironmentError("No environment \(id).") }
        let data: Data
        do { data = try Data(contentsOf: file) } catch { throw EnvironmentError("Environment \(id): record.json could not be read.") }
        do { return try Self.decoder.decode(EnvironmentRecord.self, from: data) } catch {
            throw EnvironmentError("Environment \(id): record.json is invalid.")
        }
    }

    /// Every readable record, oldest first. Folders without a valid id or record are skipped, so one broken record never
    /// hides the others.
    public func list() -> [EnvironmentRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: environmentsDirectory.path)) ?? []
        return names.filter(EnvironmentRecord.isValidID).compactMap { try? load(id: $0) }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

// MARK: - Exit codes

public enum EnvExitCode: Int32, Sendable, CaseIterable {
    case ok = 0
    /// Something failed; destroy already ran.
    case failure = 1
    case usage = 2
    /// The AWS account is not in sandboxes.json.
    case accountNotListed = 3
    /// Another environment holds the sandbox.
    case sandboxReserved = 4
    /// Destroy finished but resources were left behind.
    case leftovers = 5
    case interrupted = 130
}

// MARK: - Runner protocol

/// `.protected` marks steps that must run to the end even after an interrupt, such as destroy.
public enum EnvPhase: String, Sendable, Equatable {
    case normal, protected
}

/// The status a runner returns when it killed the child for running past `timeout`.
public let EnvRunnerTimedOutStatus: Int32 = 124

/// Runs terraform, aws and the load command for `env`. `timeout` nil means no limit.
public protocol EnvRunner: Sendable {
    func run(_ args: [String], in dir: URL, env: [String: String], phase: EnvPhase, echo: Bool, timeout: TimeInterval?) -> CommandResult
}

/// Set from a signal handler or another thread when the user asks to stop; read by the steps between commands.
public final class EnvInterrupt: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    public init() {}

    public var requested: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); flag = newValue; lock.unlock() }
    }

    public func request() { requested = true }
}
