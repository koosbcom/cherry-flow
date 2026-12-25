import Foundation

// CF-363: under launchd the agent gets almost no PATH, so git and gh are looked up in fixed folders and called by full path.
// CF-568: one list of folders for every tool (claude, codex, agy, git, gh, node), led by the app's own tools folder.

/// Where the app installs tools of its own, without Homebrew or npm. Not `Cherry Flow/bin`, which holds the CLI link.
public func appToolsDirectory(home: String) -> URL {
    URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Library/Application Support/Cherry Flow/tools/bin", isDirectory: true)
}

/// The folders tools are looked for in, in order: the app's tools folder, ~/.local/bin, Homebrew, /usr/local/bin,
/// ~/.npm-global/bin (only with `includeNpmGlobal`), the PATH entries, then /usr/bin. No trailing slashes, no repeats.
public func toolSearchRoots(home: String, path: String, includeNpmGlobal: Bool = true) -> [String] {
    func trimmed(_ dir: String) -> String {
        var result = dir
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }
    let home = trimmed(home)
    let prefix = home == "/" ? "" : home
    var dirs: [String] = []
    if !home.isEmpty { dirs += [trimmed(appToolsDirectory(home: home).path), "\(prefix)/.local/bin"] }
    dirs += ["/opt/homebrew/bin", "/usr/local/bin"]
    if includeNpmGlobal && !home.isEmpty { dirs.append("\(prefix)/.npm-global/bin") }
    dirs += path.split(separator: ":").map { trimmed(String($0)) }
    dirs.append("/usr/bin")
    var seen = Set<String>()
    return dirs.filter { seen.insert($0).inserted }
}

/// Where `git` and `gh` are, found without the shell's PATH.
public struct ToolPaths: Equatable, Sendable {
    /// Homebrew on Apple Silicon, then Homebrew on Intel or a manual install, then the system. Kept for tests; lookups use `toolSearchRoots`.
    public static let standardRoots = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
    public let roots: [String]
    public let git: String?
    /// Nil when gh is in none of the roots; the agent still starts.
    public let gh: String?

    /// Tests pass their own folders in place of the standard ones.
    public init(roots: [String]) {
        self.roots = roots
        git = ToolPaths.locate("git", in: roots)
        gh = ToolPaths.locate("gh", in: roots)
    }

    /// The folders from `toolSearchRoots`, the app's tools folder first.
    public init(home: String, path: String) {
        self.init(roots: toolSearchRoots(home: home, path: path, includeNpmGlobal: false))
    }

    /// This user's folders, without the shell's PATH, so the agent finds the same tools under launchd.
    public init() {
        self.init(home: NSHomeDirectory(), path: "")
    }

    /// The first runnable `name` in the roots, in their order.
    public static func locate(_ name: String, in roots: [String]) -> String? {
        roots.map { ($0 as NSString).appendingPathComponent(name) }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The agent's own PATH: the roots, then /bin.
    public var path: String {
        var seen = Set<String>()
        return (roots + ["/bin"]).filter { seen.insert($0).inserted }.joined(separator: ":")
    }

    /// What child processes get: the base with this PATH, and gh never prompts or checks for updates.
    public func childEnvironment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env["PATH"] = path
        env["GH_PROMPT_DISABLED"] = "1"
        env["GH_NO_UPDATE_NOTIFIER"] = "1"
        return env
    }
}

/// One log line for `gh auth status`: logged in or not. The command's output can name the account or a token, so it is never logged.
public func ghAuthLine(_ tools: ToolPaths, runner: CommandRunner, in dir: URL) -> String {
    guard let gh = tools.gh else { return "gh not found" }
    let result = runner.run([gh, "auth", "status"], in: dir)
    return result.status == 0 ? "gh auth status: logged in" : "gh auth status: not logged in (exit \(result.status))"
}
