import Foundation

// CF-363: under launchd the agent gets almost no PATH, so git and gh are looked up in fixed folders and called by full path.

/// Where `git` and `gh` are, found without the shell's PATH.
public struct ToolPaths: Equatable, Sendable {
    /// Homebrew on Apple Silicon, then Homebrew on Intel or a manual install, then the system.
    public static let standardRoots = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
    public let roots: [String]
    public let git: String?
    /// Nil when gh is in none of the roots; the agent still starts.
    public let gh: String?

    /// Tests pass their own folders in place of the standard ones.
    public init(roots: [String] = ToolPaths.standardRoots) {
        self.roots = roots
        git = ToolPaths.locate("git", in: roots)
        gh = ToolPaths.locate("gh", in: roots)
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
