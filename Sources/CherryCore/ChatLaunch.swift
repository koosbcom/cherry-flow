import Foundation

// Launches the in-app read-only chat agent through the `claude` CLI directly, enforcing read-only access with CLI tool rules and a version gate.

/// Default model for the in-app read-only chat, matching `helperStart` and `RoleModels.defaults[.question]`.
public let chatDefaultModel = "claude-sonnet-5-5"

/// Built-in tools exposed to the read-only chat agent.
public let chatBuiltInTools = ["Read", "Grep", "Glob", "Bash"]

/// The exact allow-list passed to `--allowedTools`. No `git` command is allowed so repo-configured diff/textconv programs cannot run.
public let chatAllowedTools = [
    "Read",
    "Grep",
    "Glob",
    "Bash(gh pr view *)",
    "Bash(gh pr diff *)",
    "Bash(gh pr list *)",
]

/// The deny-list passed to `--disallowedTools`. Deny rules hold in every permission mode.
/// `-c` (`gh pr view`) and `-d` (`gh pr list`) are the only boolean short flags that can bundle ahead of `-w`;
/// denying `-w*`, `-cw*`, and `-dw*` blocks every browser form without matching `--json reviews`.
public let chatDisallowedTools = [
    "Edit",
    "Write",
    "NotebookEdit",
    "WebFetch",
    "WebSearch",
    "Task",
    "Bash(git *)",
    "Bash(gh pr * --web*)",
    "Bash(gh pr * -w*)",
    "Bash(gh pr * -cw*)",
    "Bash(gh pr * -dw*)",
]

/// Minimum Claude Code version that fixes GHSA-mmgp-wc2j-qcv7 (repo `.claude/settings.json` setting mode).
private let minimumClaudeVersion = (2, 1, 53)

/// Arguments for `claude` that start or continue the chat agent read-only.
public func chatArguments(
    session: String,
    resume: Bool = false,
    model: String = chatDefaultModel,
    dirs: [String] = [],
    prompt: String
) -> [String] {
    var args = [
        "-p",
        "--output-format", "json",
        "--restricted",
        "--strict-mcp-config",
        "--permission-mode", "dontAsk",
        "--permission-prompts", "none",
        "--tools", chatBuiltInTools.joined(separator: ","),
        "--allowedTools", chatAllowedTools.joined(separator: ","),
        "--disallowedTools", chatDisallowedTools.joined(separator: ","),
    ]
    for dir in dirs {
        args.append(contentsOf: ["--add-dir", dir])
    }
    args.append(contentsOf: [
        resume ? "--resume" : "--session-id", session,
        "--model", model,
        "--", prompt,
    ])
    return args
}

/// Returns a plain reason when the installed `claude` is too old (< 2.1.53 final release) or lacks a `--restricted` option in `--help`, or `nil` when safe to use.
public func claudeReady(versionOutput: String, helpOutput: String) -> String? {
    guard let match = versionOutput.firstMatch(of: /(?:^|\s)v?(\d+)\.(\d+)\.(\d+)(-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?(?=$|\s)/),
          let major = Int(match.1),
          let minor = Int(match.2),
          let patch = Int(match.3)
    else {
        return "Could not read the Claude Code version (need 2.1.53 or later)."
    }
    let prerelease = match.4.map(String.init) ?? ""
    if (major, minor, patch) < minimumClaudeVersion || ((major, minor, patch) == minimumClaudeVersion && !prerelease.isEmpty) {
        return "Claude Code \(major).\(minor).\(patch)\(prerelease) is too old for read-only chat (need 2.1.53 or later)."
    }
    // Require an actual CLI option declaration (0-4 spaces of indentation, optional short alias, followed by EOL, flag alias, tab, or 2+ spaces).
    if helpOutput.firstMatch(of: /(?m)^[ \t]{0,4}(?:-[A-Za-z0-9],[ \t]+)?--restricted(?:[ \t]*\r?$|[ \t]*,[ \t]+-[A-Za-z0-9-]|[ \t]{2,}|\t)/) == nil {
        return "This Claude Code build does not support --restricted, which read-only chat requires."
    }
    return nil
}

/// Finds the `claude` binary in `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, and then `PATH` (a GUI app has a short `PATH`).
public func findClaude(
    home: String = FileManager.default.homeDirectoryForCurrentUser.path,
    path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
    exists: (String) -> Bool = { candidate in
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: candidate)
    }
) -> String? {
    func trimTrailingSlashes(_ dir: String) -> String {
        var result = dir
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    var directories: [String] = []
    let trimmedHome = trimTrailingSlashes(home)
    if !trimmedHome.isEmpty {
        directories.append(trimmedHome == "/" ? "/.local/bin" : "\(trimmedHome)/.local/bin")
    }
    directories.append("/opt/homebrew/bin")
    directories.append("/usr/local/bin")
    for entry in path.split(separator: ":") {
        let dir = trimTrailingSlashes(String(entry))
        if !dir.isEmpty {
            directories.append(dir)
        }
    }

    var seen: Set<String> = []
    for dir in directories {
        let candidate = dir == "/" ? "/claude" : "\(dir)/claude"
        if seen.insert(candidate).inserted, exists(candidate) {
            return candidate
        }
    }
    return nil
}

/// The parsed result of one `claude -p --output-format json` turn.
public struct ChatResult: Equatable, Sendable {
    public var sessionID: String
    public var result: String
    public var isError: Bool

    public init(sessionID: String, result: String, isError: Bool) {
        self.sessionID = sessionID
        self.result = result
        self.isError = isError
    }
}

/// Reads session id, result text, and error flag from `claude -p --output-format json` output.
public func decodeChatResult(_ data: Data) -> ChatResult? {
    struct Raw: Decodable {
        var type: String?
        var subtype: String?
        var session_id: String?
        var result: String?
        var is_error: Bool?
        var errors: [String]?
    }
    guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }
    if let type = raw.type, type != "result" { return nil }
    guard let sessionID = raw.session_id, !sessionID.isEmpty else { return nil }
    let text: String
    if let result = raw.result {
        text = result
    } else if let errors = raw.errors, !errors.isEmpty {
        text = errors.joined(separator: "\n")
    } else {
        return nil
    }
    let isError = (raw.is_error ?? false) || (raw.subtype?.hasPrefix("error") ?? false)
    return ChatResult(sessionID: sessionID, result: text, isError: isError)
}
