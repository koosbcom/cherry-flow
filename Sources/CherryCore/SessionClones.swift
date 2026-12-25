import Foundation

public struct SessionClone: Codable, Equatable, Sendable {
    public let repo: String
    public let path: URL

    public init(repo: String, path: URL) {
        self.repo = repo
        self.path = path
    }
}

/// The open session and the repository list captured when its clones were requested.
public struct SessionKey: Codable, Equatable, Sendable {
    public let kind: CloneKind.SessionKind
    public let id: String
    public let repos: [String]

    public init(kind: CloneKind.SessionKind, id: String, repos: [String]) {
        self.kind = kind
        self.id = id
        self.repos = repos
    }
}

public func sessionCloneRepos(step: ProjectStep9) -> [String] {
    step.githubRepos ?? []
}

public func sessionClonePlan(kind: CloneKind.SessionKind, id: String, repos: [String], root: URL = defaultCloneRoot) -> [SessionClone] {
    repos.compactMap { repo in
        plannedClonePath(root: root, kind: .session(kind: kind, id: id), repo: repo).map { SessionClone(repo: repo, path: $0) }
    }
}

public func sessionCloneLines(paths: [SessionClone]) -> [String] {
    paths.map { "Read the code of \($0.repo) at \($0.path.path) (read-only clone, deleted when this session ends)" }
}

func sessionCloneSection(_ paths: [SessionClone]) -> String {
    paths.isEmpty ? "" : sessionCloneLines(paths: paths).joined(separator: "\n") + "\n\n"
}

public enum SessionCloneEvent: Equatable, Sendable {
    case started(CloneKind.SessionKind, String, [String])
    case ended(CloneKind.SessionKind, String)
    case projectChanged(CloneKind.SessionKind, String, [String])
    case appLaunched(open: [SessionKey])
}

public enum SessionCloneAction: Equatable, Sendable {
    case create(CloneKind.SessionKind, String, String)
    case remove(String)
    case sweep(prefixes: [String], active: [String])
}

/// Keep the repo list used at start and pass it as previousRepos when changing projects or ending the session.
public func sessionCloneActions(event: SessionCloneEvent, root: URL = defaultCloneRoot, previousRepos: [String] = []) -> [SessionCloneAction] {
    func removals(_ kind: CloneKind.SessionKind, _ id: String) -> [SessionCloneAction] {
        sessionClonePlan(kind: kind, id: id, repos: previousRepos, root: root).map { .remove($0.path.path) }
    }

    switch event {
    case .started(let kind, let id, let repos):
        return repos.map { .create(kind, id, $0) }
    case .ended(let kind, let id):
        return removals(kind, id)
    case .projectChanged(let kind, let id, let repos):
        return removals(kind, id) + repos.map { .create(kind, id, $0) }
    case .appLaunched(let open):
        let paths = open.flatMap { sessionClonePlan(kind: $0.kind, id: $0.id, repos: $0.repos, root: root) }
        return [.sweep(prefixes: sessionClonePrefixes, active: paths.map(\.path.path))]
    }
}

public struct SessionCloneRun: Equatable, Sendable {
    public fileprivate(set) var paths: [SessionClone] = []
    public fileprivate(set) var messages: [String] = []
    public fileprivate(set) var removals: [CloneRemoval] = []
}

#if os(macOS) || os(Linux)
public actor SessionCloneRunner {
    private let root: URL
    private let tools: ToolPaths
    private let runner: CloneRunner
    private let cleanupRunner: any CommandRunner

    public init(root: URL = defaultCloneRoot, tools: ToolPaths = ToolPaths(), runner: @escaping CloneRunner = runCloneTool,
                cleanupRunner: (any CommandRunner)? = nil) {
        self.root = root
        self.tools = tools
        self.runner = runner
        var environment = tools.childEnvironment()
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        self.cleanupRunner = cleanupRunner ?? CloneCleanupRunner(environment: environment)
    }

    /// Pass only the returned paths to a prompt so a failed clone does not point the agent at a missing folder.
    public func run(_ actions: [SessionCloneAction]) -> SessionCloneRun {
        var result = SessionCloneRun()
        for action in actions {
            switch action {
            case .create(let kind, let id, let repo):
                switch createClone(kind: .session(kind: kind, id: id), repo: repo, root: root, tools: tools, runner: runner) {
                case .created(let path), .reused(let path):
                    result.paths.append(SessionClone(repo: repo, path: path))
                case .failed(let detail):
                    result.messages.append(coreText("This session will continue without code from %@. %@", table: "SessionClones", repo, detail))
                }
            case .remove(let path):
                let name = URL(fileURLWithPath: path).standardizedFileURL.lastPathComponent
                guard root.isFileURL, sessionClonePrefixes.contains(where: { name.hasPrefix($0) }) else {
                    result.removals.append(.notOurs(path: path))
                    continue
                }
                result.removals.append(removeClone(path: path, root: root.path, tools: tools, runner: cleanupRunner))
            case .sweep(let prefixes, let active):
                guard root.isFileURL else { continue }
                let allowed = sessionClonePrefixes.filter(prefixes.contains)
                result.removals += sweepClones(root: root.path, prefixes: allowed, tools: tools, runner: cleanupRunner, active: Set(active))
            }
        }
        return result
    }
}
#endif
