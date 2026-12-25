import Foundation
import Testing
@testable import CherryCore

@Suite struct ToolSourcesTests {
    private let testsFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

    private var sourceText: String {
        get throws {
            let file = testsFolder.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/CherryCore/ToolSources.swift")
            return try String(contentsOf: file, encoding: .utf8)
        }
    }

    private func fixture(_ name: String) throws -> String {
        try String(contentsOf: testsFolder.appendingPathComponent("Fixtures/tool-sources/\(name)"), encoding: .utf8)
    }

    @Test("toda ferramenta tem fonte", arguments: ManagedTool.allCases)
    func everyToolHasASource(tool: ManagedTool) {
        #expect(toolSource(tool).tool == tool)
    }

    @Test("releases têm os dois artefatos", arguments: ManagedTool.allCases)
    func releasesHaveBothAssets(tool: ManagedTool) throws {
        guard case let .githubRelease(repo, arm64, x64, checksum, binaryPath, trust) = toolSource(tool).install else { return }
        #expect(repo.split(separator: "/").count == 2)
        #expect(arm64.contains("arm64") || arm64.contains("aarch64"))
        #expect(x64.contains("x86_64") || x64.contains("amd64"))
        #expect(arm64 != x64)
        #expect([arm64, x64].allSatisfy { $0.hasSuffix(".zip") || $0.hasSuffix(".tar.gz") })
        #expect(!binaryPath.isEmpty && !binaryPath.hasPrefix("/"))
        if checksum == nil {
            // Without a checksum the source must say why, and nothing else can vouch for an unnotarized binary.
            #expect(try sourceText.contains("// No checksum (\(tool.rawValue)):"))
            #expect(trust != .sha256FromRelease)
        }
        if case let .notarized(teamID) = trust {
            #expect(teamID.count == 10)
        }
    }

    @Test("login só com hosts https", arguments: ManagedTool.allCases)
    func loginOnlyOnHTTPS(tool: ManagedTool) throws {
        guard let login = toolSource(tool).login else {
            #expect(tool == .git)
            #expect(try sourceText.contains("// No login (\(tool.rawValue)):"))
            return
        }
        #expect(!login.arguments.isEmpty)
        #expect(!login.allowedHosts.isEmpty)
        for url in login.allowedHosts {
            #expect(url.scheme == "https")
            #expect(url.host?.isEmpty == false)
        }
    }

    @Test("sem npm nem Homebrew")
    func noPackageManagersOrTerminal() throws {
        #expect(try sourceText.firstMatch(of: /npm|brew|Terminal/) == nil)
        for tool in ManagedTool.allCases {
            guard case let .officialScript(url) = toolSource(tool).install else { continue }
            #expect(url.scheme == "https")
        }
    }

    @Test("Google só em ASWebAuthenticationSession", arguments: ManagedTool.allCases)
    func googleNeverInWebView(tool: ManagedTool) {
        guard let login = toolSource(tool).login else { return }
        if login.allowedHosts.contains(where: { $0.host?.contains("google") == true }) {
            #expect(login.window == .authSession)
        }
    }

    @Test func gitComesFromApple() {
        let git = toolSource(.git)
        #expect(git.install == .appleCommandLineTools)
        #expect(git.update == .softwareUpdate)
    }

    @Test func releaseNamesFillVersionAndArch() {
        guard case let .githubRelease(_, arm64, x64, checksum, binaryPath, _) = toolSource(.gh).install else {
            Issue.record("gh should come from a GitHub release")
            return
        }
        #expect(releaseName(arm64, tag: "v9.8.7", arm64: true) == "gh_9.8.7_macOS_arm64.zip")
        #expect(releaseName(x64, tag: "v9.8.7", arm64: false) == "gh_9.8.7_macOS_amd64.zip")
        #expect(releaseName(checksum ?? "", tag: "v9.8.7", arm64: true) == "gh_9.8.7_checksums.txt")
        #expect(releaseName(binaryPath, tag: "v9.8.7", arm64: false) == "gh_9.8.7_macOS_amd64/bin/gh")
        #expect(releaseName("codex-package-aarch64-apple-darwin.tar.gz", tag: "rust-v0.1.2", arm64: true) == "codex-package-aarch64-apple-darwin.tar.gz")
    }

    @Test func claudePrintsAndHandsOverTheURL() throws {
        let printed = try #require(loginPrompt(in: fixture("claude-login.txt"), for: .claude))
        #expect(printed.url.host == "claude.ai")
        let browser = try #require(loginPrompt(in: fixture("claude-login-browser.txt"), for: .claude))
        #expect(browser.url.host == "claude.com")
        #expect(browser.url.absoluteString.contains("redirect_uri=http%3A%2F%2Flocalhost%3A"))
        #expect(toolSource(.claude).login?.urlCapture == .browserEnv("BROWSER"))
    }

    @Test func codexPrintsTheURLAndUsesPort1455() throws {
        let prompt = try #require(loginPrompt(in: fixture("codex-login.txt"), for: .codex))
        #expect(prompt.url.host == "auth.openai.com")
        #expect(prompt.url.absoluteString.contains("127.0.0.1%3A1455"))
        #expect(prompt.code == nil)
        #expect(toolSource(.codex).login?.callback == .localhost(port: 1455))
    }

    @Test func agyPrintsAGoogleURL() throws {
        let prompt = try #require(loginPrompt(in: fixture("agy-login.txt"), for: .agy))
        #expect(prompt.url.host == "accounts.google.com")
    }

    @Test func ghPrintsADeviceCode() throws {
        let prompt = try #require(loginPrompt(in: fixture("gh-login.txt"), for: .gh))
        #expect(prompt.url.absoluteString == "https://github.com/login/device")
        #expect(prompt.code == "AB12-CD34")
    }

    @Test func refusesPagesOutsideTheAllowedHosts() {
        #expect(loginPrompt(in: "visit https://example.com/login", for: .claude) == nil)
        #expect(loginPrompt(in: "Open this URL: https://github.com/login/device", for: .gh) == nil)
        #expect(loginPrompt(in: "https://github.com/login/device AB12-CD34", for: .git) == nil)
    }

    @Test func fixturesHoldNoAccounts() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: testsFolder.appendingPathComponent("Fixtures/tool-sources").path)
        #expect(names.count == 5)
        for name in names {
            let text = try fixture(name)
            #expect(text.firstMatch(of: /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) == nil, "\(name) has an e-mail")
            #expect(text.firstMatch(of: /gh[opsu]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9]{20,}|ya29\./) == nil, "\(name) has a token")
        }
    }
}
