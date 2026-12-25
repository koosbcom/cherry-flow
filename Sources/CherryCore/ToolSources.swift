import Foundation

// Where the app gets each tool, how it updates it and how it signs in, without the user typing a command.
// Every value below was checked on 2026-12-25 (macOS 27.0.1, arm64); the PR for CF-569 has the commands and output.

public enum ManagedTool: String, CaseIterable, Sendable {
    case claude, codex, agy, gh, git

    public var binary: String { rawValue }
}

/// How a downloaded release is trusted before the app runs it.
public enum ReleaseTrust: Equatable, Sendable {
    /// Developer ID signed and notarized by this team; the SHA-256 from the release is still checked first.
    case notarized(teamID: String)
    /// Not notarized: only the SHA-256 published in the same release vouches for it.
    case sha256FromRelease
}

public enum ToolInstall: Equatable, Sendable {
    /// The vendor's own install script, run with `/bin/bash`; it checks its own checksum.
    case officialScript(URL)
    /// An archive from the repo's latest GitHub release. `{version}` in a name is the tag without its leading `v`.
    case githubRelease(repo: String, assetArm64: String, assetX64: String, checksumAsset: String?, binaryPath: String, trust: ReleaseTrust)
    /// Apple's Command Line Tools, through the system dialog `xcode-select --install` opens.
    case appleCommandLineTools
}

public enum ToolUpdate: Equatable, Sendable {
    /// Run the installed tool with these arguments.
    case command([String])
    /// Download and install the latest release again.
    case reinstall
    /// Apple ships updates in System Settings › General › Software Update.
    case softwareUpdate
}

/// How the app learns the sign-in page the CLI wants opened.
public enum LoginURLCapture: Equatable, Sendable {
    /// The CLI calls the program named by this variable with the URL as its first argument.
    case browserEnv(String)
    /// The CLI prints the URL on its own line of output.
    case outputLine
    /// The CLI prints a one-time code and the page where the user types it.
    case deviceCode
}

/// Where the sign-in page sends the browser back once the user is done.
public enum LoginCallback: Equatable, Sendable {
    case localhost(port: Int)
    /// A free port picked on each run; it is in the `redirect_uri` of the URL.
    case localhostAnyPort
    /// Device flow: the CLI polls the server and nothing comes back to this Mac.
    case none
}

public enum LoginWindow: Equatable, Sendable {
    /// `ASWebAuthenticationSession`: the default, and the only window Google accepts for its sign-in.
    case authSession
    /// `WKWebView`, only for pages proven to work there and offering no Google sign-in.
    case webView
}

public struct LoginSource: Equatable, Sendable {
    public let arguments: [String]
    public let urlCapture: LoginURLCapture
    /// True when the CLI waits for Enter on stdin before it goes on.
    public let needsEnter: Bool
    /// True when the CLI opens the default browser itself, whatever `BROWSER` says.
    public let opensSystemBrowser: Bool
    public let callback: LoginCallback
    /// Origins the sign-in may start on; every one is `https`.
    public let allowedHosts: [URL]
    public let window: LoginWindow
}

public struct ToolSource: Equatable, Sendable {
    public let tool: ManagedTool
    public let install: ToolInstall
    public let update: ToolUpdate
    public let login: LoginSource?
}

private func https(_ host: String) -> URL {
    URL(string: "https://\(host)")!
}

public func toolSource(_ tool: ManagedTool) -> ToolSource {
    switch tool {
    case .claude:
        // The script downloads a native binary (no Node) from downloads.claude.ai and checks the SHA-256 in its manifest.
        // That binary is notarized by Anthropic PBC (Q6L2SF6YDW).
        return ToolSource(
            tool: tool,
            install: .officialScript(URL(string: "https://claude.ai/install.sh")!),
            update: .command(["update"]),
            login: LoginSource(
                arguments: ["auth", "login"],
                urlCapture: .browserEnv("BROWSER"),
                needsEnter: false,
                opensSystemBrowser: false,
                callback: .localhostAnyPort,
                allowedHosts: [https("claude.ai"), https("claude.com")],
                window: .authSession
            )
        )
    case .codex:
        // The package archive keeps bin/codex next to the helpers and resources it loads, so the whole folder stays.
        // `codex update` only knows the installs it made itself, so the app installs the release again.
        return ToolSource(
            tool: tool,
            install: .githubRelease(
                repo: "openai/codex",
                assetArm64: "codex-package-aarch64-apple-darwin.tar.gz",
                assetX64: "codex-package-x86_64-apple-darwin.tar.gz",
                checksumAsset: "codex-package_SHA256SUMS",
                binaryPath: "bin/codex",
                trust: .notarized(teamID: "2DC432GLL2")
            ),
            update: .reinstall,
            login: LoginSource(
                arguments: ["login"],
                // Codex ignores BROWSER on macOS and always opens the default browser too.
                urlCapture: .outputLine,
                needsEnter: false,
                opensSystemBrowser: true,
                callback: .localhost(port: 1455),
                allowedHosts: [https("auth.openai.com")],
                window: .authSession
            )
        )
    case .agy:
        // The script reads a manifest, downloads a tar.gz from storage.googleapis.com and checks its SHA-512.
        // The binary is notarized by Google LLC (EQHXZ8M8AV) and also updates itself in the background.
        return ToolSource(
            tool: tool,
            install: .officialScript(URL(string: "https://antigravity.google/cli/install.sh")!),
            update: .command(["update"]),
            login: LoginSource(
                arguments: ["login"],
                // agy ignores BROWSER and opens the default browser itself; the URL is printed too.
                urlCapture: .outputLine,
                needsEnter: false,
                opensSystemBrowser: true,
                callback: .localhostAnyPort,
                allowedHosts: [https("accounts.google.com")],
                window: .authSession
            )
        )
    case .gh:
        // Without a TTY, gh prints the code and the page and never waits for Enter or opens a browser.
        return ToolSource(
            tool: tool,
            install: .githubRelease(
                repo: "cli/cli",
                assetArm64: "gh_{version}_macOS_arm64.zip",
                assetX64: "gh_{version}_macOS_amd64.zip",
                checksumAsset: "gh_{version}_checksums.txt",
                binaryPath: "gh_{version}_macOS_{arch}/bin/gh",
                trust: .notarized(teamID: "VEKTX9H2N7")
            ),
            update: .reinstall,
            login: LoginSource(
                arguments: ["auth", "login", "--web", "--hostname", "github.com", "--git-protocol", "https", "--clipboard"],
                urlCapture: .deviceCode,
                needsEnter: false,
                opensSystemBrowser: false,
                callback: .none,
                allowedHosts: [https("github.com")],
                window: .authSession
            )
        )
    case .git:
        // No login (git): git has no account of its own. It reaches GitHub with the gh login, through `gh auth setup-git`.
        return ToolSource(tool: tool, install: .appleCommandLineTools, update: .softwareUpdate, login: nil)
    }
}

/// The asset or path name for one release: `{version}` is the tag without a leading `v`, `{arch}` is `arm64` or `amd64`.
public func releaseName(_ template: String, tag: String, arm64: Bool) -> String {
    let version = tag.drop { !$0.isNumber }
    return template
        .replacingOccurrences(of: "{version}", with: String(version))
        .replacingOccurrences(of: "{arch}", with: arm64 ? "arm64" : "amd64")
}

/// What a login run printed that the app needs to show its window.
public struct LoginPrompt: Equatable, Sendable {
    public let url: URL
    public let code: String?
}

/// Reads the sign-in page (and the device code, for gh) from a login run's output. Nil when the page is not on an allowed host.
public func loginPrompt(in output: String, for tool: ManagedTool) -> LoginPrompt? {
    guard let login = toolSource(tool).login else { return nil }
    let allowed = Set(login.allowedHosts.compactMap(\.host))
    let url = output.matches(of: /https:\/\/[^\s"'<>]+/).lazy
        .compactMap { URL(string: String($0.output)) }
        .first { $0.host.map(allowed.contains) ?? false }
    guard let url else { return nil }
    guard login.urlCapture == .deviceCode else { return LoginPrompt(url: url, code: nil) }
    guard let code = output.firstMatch(of: /\b[A-Z0-9]{4}-[A-Z0-9]{4}\b/) else { return nil }
    return LoginPrompt(url: url, code: String(code.output))
}
