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

    /// The https URLs a recorded login output holds, in order.
    private func pages(in text: String) -> [URL] {
        text.matches(of: /https:\/\/[^\s"'<>]+/).compactMap { URL(string: String($0.output)) }
    }

    /// The fixture's sign-in page: the first https URL, which must be on one of the tool's allowed hosts.
    private func page(_ name: String, for tool: ManagedTool) throws -> URL {
        let url = try #require(pages(in: fixture(name)).first)
        let hosts = toolSource(tool).login?.allowedHosts.compactMap(\.host) ?? []
        #expect(hosts.contains(url.host ?? ""), "\(name) starts on \(url.host ?? "no host")")
        return url
    }

    @Test func claudePrintsAndHandsOverTheURL() throws {
        #expect(try page("claude-login.txt", for: .claude).host == "claude.ai")
        let browser = try page("claude-login-browser.txt", for: .claude)
        #expect(browser.host == "claude.com")
        #expect(browser.absoluteString.contains("redirect_uri=http%3A%2F%2Flocalhost%3A"))
        #expect(toolSource(.claude).login?.urlCapture == .browserEnv("BROWSER"))
        #expect(toolSource(.claude).login?.callback == .localhostAnyPort)
    }

    @Test func codexUsesPort1455ThenFallsBackTo1457() throws {
        #expect(toolSource(.codex).login?.callback == .localhost(ports: [1455, 1457]))
        #expect(try page("codex-login.txt", for: .codex).absoluteString.contains("127.0.0.1%3A1455"))
        #expect(try fixture("codex-login.txt").contains("http://localhost:1455."))
        #expect(try page("codex-login-fallback.txt", for: .codex).absoluteString.contains("127.0.0.1%3A1457"))
        #expect(try fixture("codex-login-fallback.txt").contains("http://localhost:1457."))
        #expect(toolSource(.codex).login?.urlCapture == .outputLine)
    }

    @Test func agyPrintsAGoogleURL() throws {
        #expect(try page("agy-login.txt", for: .agy).host == "accounts.google.com")
        #expect(toolSource(.agy).login?.callback == .localhostAnyPort)
    }

    @Test func ghPrintsADeviceCode() throws {
        #expect(try page("gh-login.txt", for: .gh).absoluteString == "https://github.com/login/device")
        #expect(try fixture("gh-login.txt").firstMatch(of: /One-time code \([A-Z0-9]{4}-[A-Z0-9]{4}\)/) != nil)
        #expect(toolSource(.gh).login?.urlCapture == .deviceCode)
        #expect(toolSource(.gh).login?.callback == LoginCallback.none)
    }

    @Test("binários passam em codesign -R=notarized", arguments: ManagedTool.allCases)
    func notarizedBinariesPassedTheCheck(tool: ManagedTool) throws {
        guard tool != .git else { return }
        let lines = try fixture("notarization.txt").split(separator: "\n").map(String.init)
        #expect(lines.contains("\(tool.rawValue): explicit requirement satisfied"))
        #expect(lines.contains("\(tool.rawValue): exit 0"))
        if case let .githubRelease(_, _, _, _, _, .notarized(teamID)) = toolSource(tool).install {
            #expect(lines.contains("\(tool.rawValue): TeamIdentifier=\(teamID)"))
        }
    }

    @Test func adHocControlFailsTheNotarizedCheck() throws {
        let lines = try fixture("notarization.txt").split(separator: "\n").map(String.init)
        #expect(lines.contains("control-adhoc: code failed to satisfy specified code requirement(s)"))
        #expect(lines.contains("control-adhoc: exit 3"))
    }

    @Test func appBundleDownloadGetsNoQuarantine() throws {
        let text = try fixture("quarantine-download.txt")
        #expect(text.contains("LSFileQuarantineEnabled=absent ->"))
        #expect(text.contains("LSFileQuarantineEnabled=true ->"))
        #expect(text.components(separatedBy: "com.apple.provenance:").count == 3)
        #expect(!text.contains("com.apple.quarantine"))
    }

    @Test func fixturesHoldNoAccounts() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: testsFolder.appendingPathComponent("Fixtures/tool-sources").path)
        #expect(names.count == 8)
        for name in names {
            let text = try fixture(name)
            #expect(text.firstMatch(of: /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) == nil, "\(name) has an e-mail")
            #expect(text.firstMatch(of: /gh[opsu]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9]{20,}|ya29\./) == nil, "\(name) has a token")
        }
    }
}
