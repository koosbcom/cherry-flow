import Foundation
import Testing
@testable import CherryCore

// CF-363: launchd gives the agent almost no PATH, so git and gh are found in fixed folders. Every sample is invented.

private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    let answer: CommandResult
    init(_ answer: CommandResult) { self.answer = answer }
    func run(_ args: [String], in dir: URL) -> CommandResult { commands.append(args); return answer }
}

/// Three folders that stand in for /opt/homebrew/bin, /usr/local/bin and /usr/bin, in that order.
private func fakeRoots() throws -> (URL, [String]) {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("cf-tools-\(UUID().uuidString.prefix(8))")
    let roots = ["opt/homebrew/bin", "usr/local/bin", "usr/bin"].map { base.appendingPathComponent($0) }
    for r in roots { try FileManager.default.createDirectory(at: r, withIntermediateDirectories: true) }
    return (base, roots.map(\.path))
}
private func tool(_ folder: String, _ name: String, executable: Bool = true) throws {
    let path = (folder as NSString).appendingPathComponent(name)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: path)
}

@Suite struct ToolPathsTests {
    @Test("T26 tools found without the shell PATH") func found() throws {
        let (base, roots) = try fakeRoots()
        defer { try? FileManager.default.removeItem(at: base) }
        try tool(roots[0], "gh")
        try tool(roots[1], "git")
        try tool(roots[2], "git")
        try tool(roots[0], "git", executable: false) // not runnable: skipped
        let tools = ToolPaths(roots: roots)
        #expect(tools.gh == roots[0] + "/gh")
        #expect(tools.git == roots[1] + "/git")

        let env = tools.childEnvironment(["HOME": "/Users/someone", "PATH": "/somewhere/else"])
        #expect(env["PATH"] == (roots + ["/bin"]).joined(separator: ":"))
        #expect(env["GH_PROMPT_DISABLED"] == "1")
        #expect(env["GH_NO_UPDATE_NOTIFIER"] == "1")
        #expect(env["HOME"] == "/Users/someone")
    }

    @Test("T26 the standard folders and PATH, in order") func standard() {
        #expect(ToolPaths.standardRoots == ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"])
        #expect(ToolPaths(roots: ToolPaths.standardRoots).childEnvironment([:])["PATH"] == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    }

    @Test("T26 gh not found: nil, and the children still get PATH and both GH_ variables") func ghMissing() throws {
        let (base, roots) = try fakeRoots()
        defer { try? FileManager.default.removeItem(at: base) }
        try tool(roots[2], "git")
        let tools = ToolPaths(roots: roots)
        #expect(tools.gh == nil)
        #expect(tools.git == roots[2] + "/git")
        let env = tools.childEnvironment([:])
        #expect(env["PATH"] == (roots + ["/bin"]).joined(separator: ":"))
        #expect(env["GH_PROMPT_DISABLED"] == "1")
        #expect(env["GH_NO_UPDATE_NOTIFIER"] == "1")

        let runner = FakeRunner(CommandResult(status: 0, out: "", err: ""))
        #expect(ghAuthLine(tools, runner: runner, in: base) == "gh not found")
        #expect(runner.commands.isEmpty)
    }

    @Test("T26 gh auth status is logged as one line, never with the command's output") func authLine() throws {
        let (base, roots) = try fakeRoots()
        defer { try? FileManager.default.removeItem(at: base) }
        try tool(roots[1], "gh")
        let tools = ToolPaths(roots: roots)

        let good = FakeRunner(CommandResult(status: 0, out: "", err: "Logged in to github.com account someone (keyring)\n  - Token: gho_invented123\n"))
        let line = ghAuthLine(tools, runner: good, in: base)
        #expect(line == "gh auth status: logged in")
        #expect(good.commands == [[roots[1] + "/gh", "auth", "status"]])

        let bad = FakeRunner(CommandResult(status: 1, out: "", err: "You are not logged into any GitHub hosts. gho_invented123"))
        let failed = ghAuthLine(tools, runner: bad, in: base)
        #expect(failed == "gh auth status: not logged in (exit 1)")
        #expect(!failed.contains("gho_"))
    }

    // CF-568: one list of folders, the app's tools folder first.

    @Test("pasta do app vem primeiro") func appFolderFirst() {
        let home = "/Users/invented/"
        let app = "/Users/invented/Library/Application Support/Cherry Flow/tools/bin"
        #expect(appToolsDirectory(home: "/Users/invented").path == app)
        let path = "/custom/one/:/opt/homebrew/bin::/usr/bin:/custom/two:/custom/one"
        #expect(toolSearchRoots(home: home, path: path, includeNpmGlobal: true) == [
            app, "/Users/invented/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/Users/invented/.npm-global/bin",
            "/custom/one", "/usr/bin", "/custom/two",
        ])
        #expect(toolSearchRoots(home: home, path: "/custom/one", includeNpmGlobal: false) == [
            app, "/Users/invented/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/custom/one", "/usr/bin",
        ])
    }

    @Test("acha codex só na pasta do app") func codexInAppFolder() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cf-home-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = appToolsDirectory(home: home.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try tool(folder.path, "codex")
        #expect(locateAgentCLI(.codex, home: home.path, path: "") == folder.appendingPathComponent("codex").path)
    }

    @Test("acha gh só na pasta do app") func ghInAppFolder() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cf-home-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = appToolsDirectory(home: home.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try tool(folder.path, "gh")
        let tools = ToolPaths(home: home.path, path: "")
        #expect(tools.gh == folder.appendingPathComponent("gh").path)
        #expect(tools.roots.first == folder.path)
    }

    @Test("plist leva a pasta do app no PATH") func plistHasAppFolder() {
        let home = "/Users/invented"
        let plist = agentPlist(label: "dev.cherryflow.agent", program: "/x/cherry-agent", logs: "/l", home: home)
        let path = ToolPaths.agentPath(home: home)
        #expect(path.hasPrefix(appToolsDirectory(home: home).path + ":"))
        #expect(path.hasSuffix(":/usr/bin:/bin"))
        #expect(plist.contains("<key>PATH</key>\n\t\t<string>\(path)</string>"))
    }
}
