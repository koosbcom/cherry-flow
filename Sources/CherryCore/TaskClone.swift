import Foundation

public enum CloneKind: Equatable, Sendable {
    public enum SessionKind: String, Codable, Equatable, Sendable {
        case interview, planner, chat
    }

    case task(card: String, run: String? = nil)
    case read(card: String)
    case session(kind: SessionKind, id: String)

    fileprivate var folderParts: (label: String, id: String) {
        switch self {
        case .task(let card, _): ("task", card)
        case .read(let card): ("read", card)
        case .session(let kind, let id): (kind.rawValue, id)
        }
    }

    fileprivate var forWriting: Bool {
        if case .task = self { return true }
        return false
    }
}

/// Where an agent puts extra copies of the repo and their builds. Git ignores it, so it goes with the clone and never counts as unsent work.
let cloneScratchFolder = ".cherry-scratch"

public var defaultCloneRoot: URL {
    defaultHome.appendingPathComponent("Library/Application Support/Cherry Flow/clones", isDirectory: true)
}

private func validCloneRepo(_ repo: String) -> Bool {
    !repo.contains("..") && isGitHubRepoName(repo)
}

private func isCloneSymlink(_ url: URL) -> Bool {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
}

public func validCloneID(_ id: String) -> Bool {
    id != "." && !id.contains("..") && id.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil
}

public func clonePath(root: URL = defaultCloneRoot, kind: CloneKind, repo: String) -> URL? {
    guard let folder = plannedClonePath(root: root, kind: kind, repo: repo), !isCloneSymlink(folder) else { return nil }
    return folder
}

func plannedClonePath(root: URL, kind: CloneKind, repo: String) -> URL? {
    let (label, id) = kind.folderParts
    guard root.isFileURL, validCloneRepo(repo), validCloneID(id) else { return nil }

    let slug = repo.replacingOccurrences(of: "/", with: "-")
    var name = "cf-\(label)-\(id)-\(slug)"
    if case .task(_, let run?) = kind {
        guard validCloneID(run) else { return nil }
        name += "-\(run)"
    }
    guard name.utf8.count <= 255 else { return nil }

    return root.standardizedFileURL.appendingPathComponent(name, isDirectory: true)
}

public struct CloneCommand: Equatable, Sendable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]

    fileprivate init(_ executable: String, _ arguments: [String], tools: ToolPaths) {
        self.executable = executable
        self.arguments = arguments
        var environment = tools.childEnvironment()
        environment["GH_HOST"] = "github.com"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        self.environment = environment
    }
}

public func cloneCommand(kind: CloneKind, repo: String, path: URL, tools: ToolPaths) -> CloneCommand? {
    guard let gh = tools.gh, validCloneRepo(repo), path.isFileURL else { return nil }
    let options = kind.forWriting ? ["--filter=blob:none"] : ["--depth", "1"]
    return CloneCommand(gh, ["repo", "clone", repo, path.path, "--no-upstream", "--"] + options + ["--no-recurse-submodules"], tools: tools)
}

public enum ClonePreflightIssue: Equatable, Sendable {
    case missingGH, missingGit, notLoggedIn, missingHelper, gitVersionUnavailable
    case oldGit(String)

    public var blocksClone: Bool {
        if case .oldGit = self { return false }
        return true
    }

    public var message: String {
        switch self {
        case .missingGH:
            coreText("GitHub is not connected yet. Open Provider setup and connect GitHub to copy repositories.", table: "TaskClone")
        case .missingGit:
            coreText("A tool needed to copy repositories is missing. Open Provider setup and connect GitHub to install it.", table: "TaskClone")
        case .notLoggedIn:
            coreText("GitHub is not connected yet. Open Provider setup, connect GitHub, then try again.", table: "TaskClone")
        case .missingHelper:
            coreText("GitHub is connected, but sending changes is not set up yet. Open Provider setup and connect GitHub again.", table: "TaskClone")
        case .gitVersionUnavailable:
            coreText("Could not check the tool that copies repositories. Open Provider setup, connect GitHub again, then try again.", table: "TaskClone")
        case .oldGit(let version):
            coreText("The tool that copies repositories (version %@) is out of date. Open Provider setup and connect GitHub to update it.", table: "TaskClone", version)
        }
    }
}

public typealias CloneRunner = @Sendable (CloneCommand, TimeInterval) -> CommandResult?

public enum CloneResult: Equatable, Sendable {
    case created(URL)
    case reused(URL)
    case failed(String)
}

#if os(macOS) || os(Linux)
public func runCloneTool(_ command: CloneCommand, timeout: TimeInterval) -> CommandResult? {
    runTool(command.executable, command.arguments, timeout: timeout, environment: command.environment)
}

private let cloneCheckTimeout: TimeInterval = 10

public func clonePreflight(kind: CloneKind, tools: ToolPaths = ToolPaths(), runner: CloneRunner = runCloneTool) -> [ClonePreflightIssue] {
    var issues: [ClonePreflightIssue] = []
    if let gh = tools.gh {
        let auth = runner(CloneCommand(gh, ["auth", "status", "--hostname", "github.com"], tools: tools), cloneCheckTimeout)
        if auth?.status != 0 { issues.append(.notLoggedIn) }
    } else {
        issues.append(.missingGH)
    }
    guard let git = tools.git else { return issues + [.missingGit] }

    if kind.forWriting {
        let arguments = ["config", "--get-urlmatch", "credential.helper", "https://github.com"]
        let helper = runner(CloneCommand(git, arguments, tools: tools), cloneCheckTimeout)
        if helper?.status != 0 || !usesGHHelper(helper?.out ?? "") { issues.append(.missingHelper) }
    }

    let result = runner(CloneCommand(git, ["--version"], tools: tools), cloneCheckTimeout)
    guard let result, result.status == 0, let version = firstVersion(result.out) else {
        return issues + [.gitVersionUnavailable]
    }
    if version.compare("2.50.1", options: .numeric) == .orderedAscending { issues.append(.oldGit(version)) }
    return issues
}

private func usesGHHelper(_ output: String) -> Bool {
    let value = output.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let command = value.wholeMatch(of: /!("[^"]+"|'[^']+'|[^ \t"']+)[ \t]+auth[ \t]+git-credential/)?.1 else { return false }
    let executable = command.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    return (executable as NSString).lastPathComponent == "gh"
}

private func isRequestedClone(_ path: URL, repo: String, tools: ToolPaths, runner: CloneRunner) -> Bool {
    guard let git = tools.git, !isCloneSymlink(path) else { return false }

    func inspect(_ arguments: [String]) -> String? {
        let result = runner(CloneCommand(git, ["-C", path.path] + arguments, tools: tools), cloneCheckTimeout)
        guard let result, result.status == 0 else { return nil }
        return result.out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    guard let top = inspect(["rev-parse", "--show-toplevel"]),
          URL(fileURLWithPath: top, isDirectory: true).resolvingSymlinksInPath().path == path.resolvingSymlinksInPath().path,
          let origin = inspect(["config", "--local", "--get", "remote.origin.url"]),
          let slug = githubRepo(fromRemote: origin) else { return false }
    return slug.caseInsensitiveCompare(repo) == .orderedSame
}

public func createClone(kind: CloneKind, repo: String, root: URL = defaultCloneRoot, tools: ToolPaths = ToolPaths(),
                        timeout: TimeInterval = 300, runner: CloneRunner = runCloneTool,
                        onPreflight: ([ClonePreflightIssue]) -> Void = { _ in }) -> CloneResult {
    guard let path = clonePath(root: root, kind: kind, repo: repo) else {
        return .failed(coreText("The clone folder or GitHub repository name is invalid.", table: "TaskClone"))
    }

    let files = FileManager.default
    let occupied = coreText("The clone folder already exists and does not contain a clone of %@.", table: "TaskClone", repo)
    if files.fileExists(atPath: path.path) {
        return isRequestedClone(path, repo: repo, tools: tools, runner: runner) ? .reused(path) : .failed(occupied)
    }

    let issues = clonePreflight(kind: kind, tools: tools, runner: runner)
    onPreflight(issues)
    let blockers = issues.filter(\.blocksClone)
    if !blockers.isEmpty { return .failed(blockers.map(\.message).joined(separator: "\n")) }

    // Publish only a complete clone so a failed attempt leaves the task folder free.
    let scratch = root.appendingPathComponent(".cf-clone-\(UUID())", isDirectory: true)
    do {
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    } catch {
        return .failed(coreText("Could not prepare the clone folder. Check its permissions and available disk space.", table: "TaskClone"))
    }
    defer { try? files.removeItem(at: scratch) }

    let staged = scratch.appendingPathComponent(path.lastPathComponent, isDirectory: true)
    guard let command = cloneCommand(kind: kind, repo: repo, path: staged, tools: tools) else {
        return .failed(ClonePreflightIssue.missingGH.message)
    }
    guard let result = runner(command, timeout) else {
        return .failed(coreText("Cloning %@ timed out after %@ seconds.", table: "TaskClone", repo, String(format: "%g", timeout)))
    }
    guard result.status == 0, isRequestedClone(staged, repo: repo, tools: tools, runner: runner) else {
        return .failed(coreText("Could not clone %@. Check repository access, your network connection, and available disk space.", table: "TaskClone", repo))
    }

    // Without this line the folder only looks like unsent work, so a failure to write it stops nothing.
    let exclude = staged.appendingPathComponent(".git/info/exclude")
    let patterns = (try? String(contentsOf: exclude, encoding: .utf8)) ?? ""
    try? (patterns + "\n/\(cloneScratchFolder)/\n").write(to: exclude, atomically: true, encoding: .utf8)

    do {
        try files.moveItem(at: staged, to: path)
        return .created(path)
    } catch {
        if files.fileExists(atPath: path.path) || isCloneSymlink(path) {
            return isRequestedClone(path, repo: repo, tools: tools, runner: runner) ? .reused(path) : .failed(occupied)
        }
        return .failed(coreText("Could not prepare the clone folder. Check its permissions and available disk space.", table: "TaskClone"))
    }
}
#endif
