import Foundation

public enum AgentProvider: String, CaseIterable, Sendable {
    case claudeAgent, codex, antigravity

    public var binary: String {
        switch self {
        case .claudeAgent: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }

    public var displayName: String {
        switch self {
        case .claudeAgent: coreText("Claude Code", table: "Onboarding")
        case .codex: coreText("Codex", table: "Onboarding")
        case .antigravity: coreText("Antigravity", table: "Onboarding")
        }
    }

    public var minimumVersion: String? { self == .claudeAgent ? "2.1.348" : nil }
    public var versionArguments: [String] { ["--version"] }

    public var statusArguments: [String] {
        switch self {
        case .claudeAgent: ["auth", "status", "--json"]
        case .codex: ["login", "status"]
        case .antigravity: ["login", "--status"]
        }
    }

    public var loginArguments: [String] {
        switch self {
        case .claudeAgent: ["auth", "login"]
        case .codex, .antigravity: ["login"]
        }
    }
}

private func agentSearchDirectories(home: String, path: String, includeNpmGlobal: Bool = true) -> [String] {
    func trimTrailingSlashes(_ dir: String) -> String {
        var result = dir
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    let trimmedHome = trimTrailingSlashes(home)
    let homePrefix = trimmedHome == "/" ? "" : trimmedHome
    var directories: [String] = []
    if !trimmedHome.isEmpty {
        directories.append("\(homePrefix)/.local/bin")
    }
    directories += ["/opt/homebrew/bin", "/usr/local/bin"]
    if includeNpmGlobal && !trimmedHome.isEmpty {
        directories.append("\(homePrefix)/.npm-global/bin")
    }
    directories += path.split(separator: ":").map { trimTrailingSlashes(String($0)) }

    var seen = Set<String>()
    return directories.filter { seen.insert($0).inserted }
}

@usableFromInline
func agentExecutableExists(_ candidate: String) -> Bool {
    var isDirectory: ObjCBool = false
    let files = FileManager.default
    return files.fileExists(atPath: candidate, isDirectory: &isDirectory)
        && !isDirectory.boolValue && files.isExecutableFile(atPath: candidate)
}

private func locateExecutable(_ binary: String, directories: [String], exists: (String) -> Bool) -> String? {
    for dir in directories {
        let candidate = dir == "/" ? "/\(binary)" : "\(dir)/\(binary)"
        if exists(candidate) { return candidate }
    }
    return nil
}

public func locateAgentCLI(
    _ provider: AgentProvider,
    home: String = FileManager.default.homeDirectoryForCurrentUser.path,
    path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
    exists: (String) -> Bool = agentExecutableExists
) -> String? {
    locateAgentCLI(provider, home: home, path: path, includeNpmGlobal: true, exists: exists)
}

func locateAgentCLI(
    _ provider: AgentProvider,
    home: String,
    path: String,
    includeNpmGlobal: Bool,
    exists: (String) -> Bool
) -> String? {
    let directories = agentSearchDirectories(home: home, path: path, includeNpmGlobal: includeNpmGlobal)
    return locateExecutable(provider.binary, directories: directories, exists: exists)
}

/// Returns an executable and its arguments. The caller decides whether to run the installer.
public func agentInstallCommand(
    _ provider: AgentProvider,
    home: String = FileManager.default.homeDirectoryForCurrentUser.path,
    path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
    exists: (String) -> Bool = agentExecutableExists
) -> [String]? {
    switch provider {
    case .claudeAgent:
        return ["/bin/bash", "-o", "pipefail", "-c", "/usr/bin/curl -fsSL https://claude.ai/install.sh | /bin/bash"]
    case .codex:
        let directories = agentSearchDirectories(home: home, path: path)
        if let npm = locateExecutable("npm", directories: directories, exists: exists) {
            return [npm, "install", "-g", "@openai/codex"]
        }
        if let brew = locateExecutable("brew", directories: directories, exists: exists) {
            return [brew, "install", "--cask", "codex"]
        }
        return nil
    case .antigravity:
        return ["/bin/bash", "-o", "pipefail", "-c", "/usr/bin/curl -fsSL https://antigravity.google/cli/install.sh | /bin/bash"]
    }
}

func parseAgentCLIVersion(_ output: String) -> (numbers: (Int, Int, Int), prerelease: String)? {
    guard let match = output.firstMatch(of: /(?:^|\s)v?(\d+)\.(\d+)\.(\d+)(-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?(?=$|\s)/),
          let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3) else {
        return nil
    }
    return ((major, minor, patch), match.4.map(String.init) ?? "")
}

/// Nil when the version can be used. Providers without a minimum accept the CLI's reported version.
public func agentVersionIssue(_ provider: AgentProvider, versionOutput: String) -> String? {
    guard let minimum = provider.minimumVersion, let required = parseAgentCLIVersion(minimum) else { return nil }
    guard let installed = parseAgentCLIVersion(versionOutput) else {
        return coreText("Could not read the %@ version. Version %@ or later is required.", table: "Onboarding", provider.displayName, minimum)
    }
    if installed.numbers < required.numbers || (installed.numbers == required.numbers && !installed.prerelease.isEmpty) {
        return coreText("%@ requires version %@ or later.", table: "Onboarding", provider.displayName, minimum)
    }
    return nil
}

public enum AgentLoginState: Equatable, Sendable {
    case connected
    case signedOut
    case apiKeyLogin
    case unknown(String)
}

/// Lowercased `codex login status` line starts that mean the CLI uses an API key, not a ChatGPT login.
private let codexAPIKeyStatusPrefixes = [
    "api key configured",
    "logged in using an api key",
    "logged in using api key",
    "logged in using amazon bedrock api key",
]

/// The caller supplies captured status output (Codex writes on stderr). Never log or return the raw output.
public func loginState(provider: AgentProvider, statusOutput: String, exitCode: Int32) -> AgentLoginState {
    switch provider {
    case .claudeAgent:
        struct ClaudeStatus: Decodable {
            enum CodingKeys: String, CodingKey { case loggedIn, authMethod }
            let loggedIn: Bool
            let authMethod: String?

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                loggedIn = try fields.decode(Bool.self, forKey: .loggedIn)
                authMethod = loggedIn ? try fields.decode(String.self, forKey: .authMethod) : nil
            }
        }
        guard exitCode == 0 else { return .signedOut }
        if let status = try? JSONDecoder().decode(ClaudeStatus.self, from: Data(statusOutput.utf8)) {
            if !status.loggedIn { return .signedOut }
            switch status.authMethod {
            case "claude.ai": return .connected
            case "api_key", "api_key_helper": return .apiKeyLogin
            default: break
            }
        }
    case .codex:
        guard exitCode == 0 else { return .signedOut }
        let lines = statusOutput.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if lines.contains(where: { line in codexAPIKeyStatusPrefixes.contains { line.hasPrefix($0) } }) {
            return .apiKeyLogin
        }
        if lines.contains("logged in using chatgpt") { return .connected }
        if lines.contains("not logged in") { return .signedOut }
    case .antigravity:
        if exitCode == 0 { return .connected }
        if exitCode == 1 { return .signedOut }
    }
    return .unknown(coreText("Could not determine the CLI login method.", table: "Onboarding"))
}

public func apiKeyRisks(provider: AgentProvider, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String] {
    let directory = URL(fileURLWithPath: home, isDirectory: true)
    switch provider {
    case .claudeAgent:
        struct ClaudeSettings: Decodable {
            enum CodingKeys: String, CodingKey { case apiKeyHelper }
            let hasHelper: Bool

            init(from decoder: Decoder) throws {
                hasHelper = try decoder.container(keyedBy: CodingKeys.self).contains(.apiKeyHelper)
            }
        }
        let url = directory.appendingPathComponent(".claude/settings.json")
        if let data = try? Data(contentsOf: url), (try? JSONDecoder().decode(ClaudeSettings.self, from: data))?.hasHelper == true {
            return [coreText("Remove apiKeyHelper from your Claude Code settings to use your subscription.", table: "Onboarding")]
        }
    case .codex:
        break
    case .antigravity:
        struct AntigravitySettings: Decodable { let modelProvider: String }
        let url = directory.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        if let data = try? Data(contentsOf: url), (try? JSONDecoder().decode(AntigravitySettings.self, from: data))?.modelProvider == "gemini" {
            return [coreText("Remove the Gemini model provider from your Antigravity settings to use your subscription.", table: "Onboarding")]
        }
    }
    return []
}

public func agentChildEnvironment(base: [String: String], provider: AgentProvider) -> [String: String] {
    let removed = [
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX",
        "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_OAUTH_TOKEN", "OPENAI_API_KEY", "CODEX_API_KEY",
        "GEMINI_API_KEY", "GOOGLE_API_KEY", "CLAUDE_CODE_RETRY_WATCHDOG",
    ]
    var environment = base
    for key in removed { environment.removeValue(forKey: key) }
    let home = base["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
    environment["PATH"] = agentSearchDirectories(home: home, path: base["PATH"] ?? "").joined(separator: ":")
    if provider == .claudeAgent { environment["CLAUDE_CODE_RETRY_WATCHDOG"] = "1" }
    return environment
}
