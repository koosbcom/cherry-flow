import Foundation

// Step 8, Part C (R150–R156): every managed vault is a git repo, pushed to a private GitHub repo. One commit per event; pushes
// are batched by the app. A push commits Sergio's own edits first, pulls with rebase and never forces. A conflict is aborted,
// leaving both sides as they were, and stops pushes for that vault until he resolves it. A repo that is not private gets nothing.

public struct CommandResult: Equatable, Sendable {
    public var status: Int32
    public var out: String
    public var err: String
    public init(status: Int32, out: String, err: String) { self.status = status; self.out = out; self.err = err }
}

public protocol CommandRunner: Sendable {
    func run(_ args: [String], in dir: URL) -> CommandResult
}

#if os(macOS) || os(Linux)
/// Runs a program found on PATH. Never asks for input: git and gh get no terminal.
public struct ProcessRunner: CommandRunner {
    public var environment: [String: String]?
    public init(environment: [String: String]? = nil) { self.environment = environment }
    public func run(_ args: [String], in dir: URL) -> CommandResult {
        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        p.currentDirectoryURL = dir
        var env = environment ?? ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GH_PROMPT_DISABLED"] = "1"
        p.environment = env
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return CommandResult(status: 127, out: "", err: "\(error)") }
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return CommandResult(status: p.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: e, as: UTF8.self))
    }
}
#endif

/// The user's home folder. iOS has no `homeDirectoryForCurrentUser`; its app sandbox stands in there.
@usableFromInline var defaultHome: URL {
    #if os(macOS) || os(Linux)
    FileManager.default.homeDirectoryForCurrentUser
    #else
    URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    #endif
}

public enum VaultGitError: Error, Equatable, CustomStringConvertible {
    case inICloud
    case failed(String)
    public var description: String {
        switch self {
        case .inICloud: "This vault is in iCloud Drive. Git and iCloud syncing one folder can corrupt it, so Cherry Flow keeps it out of git."
        case .failed(let s): s
        }
    }
}

public enum VaultPushOutcome: Equatable, Sendable {
    case pushed, nothingToPush, noRemote, offline, conflict
    case notPrivate(String)
    case failed(String)
}

/// `cherry-flow-vault` for "Cherry Flow".
public func vaultRepoName(project: String) -> String {
    let slug = project.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        .split(separator: "-").joined(separator: "-")
    return (slug.isEmpty ? "project" : slug) + "-vault"
}

/// The owner named in Settings, else the GitHub owner most of the project's repos have (ties: the first seen).
public func vaultOwner(repos: [String], override: String?) -> String? {
    if let o = override?.trimmingCharacters(in: .whitespaces), !o.isEmpty { return o }
    let owners = repos.compactMap { $0.split(separator: "/").first.map(String.init) }
    return owners.max { a, b in
        let ca = owners.filter { $0 == a }.count, cb = owners.filter { $0 == b }.count
        return ca != cb ? ca < cb : owners.firstIndex(of: a)! > owners.firstIndex(of: b)!
    }
}

public func isInICloud(_ url: URL, home: URL) -> Bool {
    let p = url.standardizedFileURL.path
    return p.hasPrefix(home.appendingPathComponent("Library/Mobile Documents").path + "/") || p.contains("/Library/Mobile Documents/")
}

public struct VaultGit: Sendable {
    public var vault: URL
    public var runner: any CommandRunner
    public var home: URL
    public init(vault: URL, runner: any CommandRunner, home: URL = defaultHome) {
        self.vault = vault; self.runner = runner; self.home = home
    }

    @discardableResult private func git(_ args: String...) -> CommandResult { runner.run(["git"] + args, in: vault) }

    /// `git init -b main`, and an author for Cherry Flow's commits when the repo has none of its own.
    public func initialize() throws {
        if isInICloud(vault, home: home) { throw VaultGitError.inICloud }
        if !FileManager.default.fileExists(atPath: vault.appendingPathComponent(".git").path) {
            let r = git("init", "-q", "-b", "main")
            guard r.status == 0 else { throw VaultGitError.failed(r.err) }
        }
        if git("config", "--local", "user.name").out.isEmpty { git("config", "user.name", "Cherry Flow") }
        if git("config", "--local", "user.email").out.isEmpty { git("config", "user.email", "cherry-flow@localhost") }
    }

    /// One commit for one event: the given paths, or everything when none are given. False when there was nothing to commit.
    @discardableResult public func commit(message: String, paths: [String] = []) throws -> Bool {
        let add = paths.isEmpty ? git("add", "-A") : runner.run(["git", "add", "--"] + paths, in: vault)
        guard add.status == 0 else { throw VaultGitError.failed(add.err) }
        if git("diff", "--cached", "--quiet").status == 0 { return false }
        let r = git("commit", "-q", "-m", message)
        guard r.status == 0 else { throw VaultGitError.failed(r.err) }
        return true
    }

    public var hasRemote: Bool { !git("remote").out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Asks gh for a private repo with this folder as `origin`. Gh's own message on failure (org rules, no access).
    public func createRepo(_ repo: String) -> CommandResult {
        runner.run(["gh", "repo", "create", repo, "--private", "--source", vault.path, "--remote", "origin"], in: vault)
    }

    /// Commit his edits, check the repo is private, pull with rebase, push. Never forces.
    public func push(repo: String) -> VaultPushOutcome {
        guard hasRemote else { return .noRemote }
        do { try commit(message: "Sergio: notes") } catch { return .failed("\(error)") }
        let v = runner.run(["gh", "repo", "view", repo, "--json", "visibility", "-q", ".visibility"], in: vault)
        guard v.status == 0 else { return .offline }
        let visibility = v.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard visibility == "PRIVATE" else { return .notPrivate(visibility) }
        let fetch = git("fetch", "-q", "origin")
        guard fetch.status == 0 else { return .offline }
        let remoteHas = git("rev-parse", "--verify", "-q", "origin/main").status == 0
        if remoteHas {
            if git("rev-list", "--count", "origin/main..HEAD").out.trimmingCharacters(in: .whitespacesAndNewlines) == "0" { return .nothingToPush }
            if git("rebase", "-q", "origin/main").status != 0 {
                git("rebase", "--abort")
                return .conflict
            }
        }
        let p = git("push", "-q", "origin", "HEAD:main")
        return p.status == 0 ? .pushed : .failed(p.err.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
