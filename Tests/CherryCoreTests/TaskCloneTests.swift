import Foundation
import Testing
@testable import CherryCore

@Suite struct TaskCloneTests {
    private let task = CloneKind.task(card: "CARD-12")
    private let repo = "example-owner/sample_repo"

    @Test func pathsUseTheCardOrSessionAndRepository() {
        let root = URL(fileURLWithPath: "/tmp/cherry-clones", isDirectory: true)
        let cases: [(CloneKind, String)] = [
            (task, "task-CARD-12"),
            (.read(card: "CARD-12"), "read-CARD-12"),
            (.session(kind: .interview, id: "s-1"), "interview-s-1"),
            (.session(kind: .planner, id: "s-2"), "planner-s-2"),
            (.session(kind: .chat, id: "s-3"), "chat-s-3")
        ]
        for (kind, name) in cases {
            #expect(clonePath(root: root, kind: kind, repo: repo)?.path == root.path + "/cf-\(name)-example-owner-sample_repo")
        }
        #expect(defaultCloneRoot.path == FileManager.default.homeDirectoryForCurrentUser.path
                + "/Library/Application Support/Cherry Flow/clones")
    }

    @Test func invalidComponentsAndEscapingLinksAreRejected() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        for id in ["", ".", "..", "a..b", "a/b", "a b", "a\\b", "a\nb"] {
            #expect(clonePath(root: root, kind: .task(card: id), repo: repo) == nil)
        }
        for invalid in ["", "repo", "owner//repo", "/owner/repo", "owner/repo/", "a/b/c", "a/..", "a/x..y", "a/x y", "-a/b"] {
            #expect(clonePath(root: root, kind: task, repo: invalid) == nil)
        }
        let destination = try #require(clonePath(root: root, kind: task, repo: repo))
        let outside = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: outside)
        #expect(clonePath(root: root, kind: task, repo: repo) == nil)
    }

    @Test func commandsUseAbsoluteToolsAndDisablePrompts() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try fakeTools(in: root)
        let gh = try #require(tools.gh)
        let path = root.appendingPathComponent("folder with spaces")
        let write = try #require(cloneCommand(kind: task, repo: repo, path: path, tools: tools))
        #expect(write.executable == gh)
        #expect(write.arguments == ["repo", "clone", repo, path.path, "--no-upstream", "--", "--filter=blob:none", "--no-recurse-submodules"])
        for kind: CloneKind in [.read(card: "C-1"), .session(kind: .chat, id: "s-1")] {
            let read = try #require(cloneCommand(kind: kind, repo: repo, path: path, tools: tools))
            #expect(read.executable == gh)
            #expect(read.arguments == ["repo", "clone", repo, path.path, "--no-upstream", "--", "--depth", "1", "--no-recurse-submodules"])
            #expect(read.environment["GIT_TERMINAL_PROMPT"] == "0")
            #expect(read.environment["GH_PROMPT_DISABLED"] == "1")
        }
        #expect(write.environment["GIT_TERMINAL_PROMPT"] == "0")
        #expect(write.environment["GH_PROMPT_DISABLED"] == "1")
        #expect(cloneCommand(kind: task, repo: "a/b/c", path: path, tools: tools) == nil)
    }

    @Test func preflightReportsMissingToolsAndLoginWithoutEchoingOutput() throws {
        let emptyTools = ToolPaths(roots: [])
        #expect(clonePreflight(kind: task, tools: emptyTools, runner: { _, _ in nil }) == [.missingGH, .missingGit])
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try fakeTools(in: root)
        let runner: CloneRunner = { command, _ in
            if command.arguments == ["auth", "status", "--hostname", "github.com"] {
                return CommandResult(status: 1, out: "", err: "discard this output")
            }
            if command.arguments == ["--version"] { return commandOK("git version 2.50.1") }
            return commandOK("!/opt/bin/gh auth git-credential")
        }
        let issues = clonePreflight(kind: task, tools: tools, runner: runner)
        #expect(issues == [.notLoggedIn])
        #expect(issues.first?.message.contains("Provider setup") == true)
        #expect(issues.first?.message.contains("discard this output") == false)
    }

    @Test("CF-574 avisos sem comandos") func plainPreflightMessages() throws {
        let issues: [ClonePreflightIssue] = [.missingGH, .missingGit, .notLoggedIn, .missingHelper, .gitVersionUnavailable, .oldGit("2.47.1")]
        let commands = ["gh auth login", "gh auth setup-git", "brew install", "git --version"]
        for language in ["en", "pt-BR"] {
            let hook = try catalogHook(language)
            for issue in issues {
                let message = withCoreText(hook) { issue.message }
                #expect(technicalWords(in: message) == [], "\(issue) \(language): \(message)")
                #expect(!commands.contains { message.contains($0) }, "\(issue) \(language): \(message)")
                #expect(message.contains(language == "en" ? "Provider setup" : "configuração dos provedores"), "\(issue) \(language): \(message)")
            }
        }
        #expect(withCoreText(try catalogHook("pt-BR")) { ClonePreflightIssue.oldGit("2.47.1").message }.contains("2.47.1"))
    }

    @Test func helperIsRequiredOnlyForWritesAndOldGitOnlyWarns() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try fakeTools(in: root)
        let runner: CloneRunner = { command, _ in
            switch command.arguments {
            case ["auth", "status", "--hostname", "github.com"]: return commandOK("")
            case ["--version"]: return commandOK("git version 2.49.0 (Apple Git-154)")
            case ["config", "--get-urlmatch", "credential.helper", "https://github.com"]:
                return commandOK("!not-gh auth git-credential")
            default: return nil
            }
        }
        let warning = ClonePreflightIssue.oldGit("2.49.0")
        #expect(clonePreflight(kind: task, tools: tools, runner: runner) == [.missingHelper, warning])
        #expect(clonePreflight(kind: .read(card: "C-1"), tools: tools, runner: runner) == [warning])
        #expect(clonePreflight(kind: .session(kind: .planner, id: "s-1"), tools: tools, runner: runner) == [warning])
        #expect(!warning.blocksClone)
        #expect(warning.message.contains("2.49.0"))
    }

    @Test func timeoutLeavesRoomToRetryAndUnexpectedFolderIsPreserved() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try fakeTools(in: root)
        let path = try #require(clonePath(root: root, kind: task, repo: repo))
        let timeoutRunner: CloneRunner = { command, timeout in
            switch command.arguments {
            case ["auth", "status", "--hostname", "github.com"]: return commandOK("")
            case ["--version"]: return commandOK("git version 2.51.0")
            case ["config", "--get-urlmatch", "credential.helper", "https://github.com"]:
                return commandOK("!\"/a path/bin/gh\" auth git-credential")
            default:
                #expect(timeout == 300)
                let arguments = command.arguments
                if arguments.count > 3 {
                    try? FileManager.default.createDirectory(atPath: arguments[3], withIntermediateDirectories: true)
                }
                return nil
            }
        }
        guard case .failed(let message) = createClone(kind: task, repo: repo, root: root, tools: tools, runner: timeoutRunner) else {
            Issue.record("Expected the clone to time out")
            return
        }
        #expect(message.contains("300"))
        #expect(!FileManager.default.fileExists(atPath: path.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["gh", "git"])
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        let marker = path.appendingPathComponent("keep")
        try Data().write(to: marker)
        guard case .failed = createClone(kind: task, repo: repo, root: root, tools: tools, runner: { _, _ in nil }) else {
            Issue.record("Expected an occupied destination to fail")
            return
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func realGitClonePreservesHistoryAndCanBeReusedOrRecreated() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try prepareRemote(in: root)
        let clones = root.appendingPathComponent("clones", isDirectory: true)
        let path = try #require(clonePath(root: clones, kind: task, repo: repo))
        #expect(createClone(kind: task, repo: repo, root: clones, tools: tools) == .created(path))
        #expect(try git(["-C", path.path, "rev-list", "--count", "HEAD"]) == "3")
        #expect(try git(["-C", path.path, "rev-parse", "--is-shallow-repository"]) == "false")
        #expect(createClone(kind: task, repo: repo, root: clones, tools: tools) == .reused(path))
        _ = try git(["-C", path.path, "remote", "set-url", "origin", "https://github.com/other-owner/sample_repo"])
        guard case .failed = createClone(kind: task, repo: repo, root: clones, tools: tools) else {
            Issue.record("Expected a clone of a different repo to fail")
            return
        }
        try FileManager.default.removeItem(at: path)
        #expect(createClone(kind: task, repo: repo, root: clones, tools: tools) == .created(path))
        #expect(try git(["-C", path.path, "rev-list", "--count", "HEAD"]) == "3")
    }

    @Test func realGitReadCloneIsShallow() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try prepareRemote(in: root)
        let kind = CloneKind.read(card: "CARD-12")
        let path = try #require(clonePath(root: root, kind: kind, repo: repo))

        #expect(createClone(kind: kind, repo: repo, root: root, tools: tools) == .created(path))
        #expect(try git(["-C", path.path, "rev-list", "--count", "HEAD"]) == "1")
        #expect(try git(["-C", path.path, "rev-parse", "--is-shallow-repository"]) == "true")
    }

    private func prepareRemote(in root: URL) throws -> ToolPaths {
        let source = root.appendingPathComponent("source")
        let bare = root.appendingPathComponent("sample.git")
        _ = try git(["init", "-b", "main", source.path])
        for index in 1...3 {
            _ = try git(["-C", source.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@localhost",
                         "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Commit \(index)"])
        }
        _ = try git(["clone", "--bare", source.path, bare.path])
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        try executable("""
        #!/bin/sh
        if [ "$1" = auth ] && [ "$2" = status ]; then exit 0; fi
        [ "$1" = repo ] && [ "$2" = clone ] || exit 1
        origin="https://github.com/$3.git"
        destination="$4"
        shift 4
        [ "$1" = --no-upstream ] && [ "$2" = -- ] || exit 2
        shift 2
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null /usr/bin/git clone "$@" "file://${0%/*}/../sample.git" "$destination" &&
        /usr/bin/git -C "$destination" remote set-url origin "$origin"
        """, at: bin.appendingPathComponent("gh"))
        try executable(#"""
        #!/bin/sh
        if [ "$1" = config ] && [ "$2" = --get-urlmatch ]; then
            printf '%s\n' "!${0%/*}/gh auth git-credential"
            exit 0
        fi
        exec /usr/bin/git "$@"
        """#, at: bin.appendingPathComponent("git"))
        return ToolPaths(roots: [bin.path, "/usr/bin"])
    }

    private func git(_ arguments: [String]) throws -> String {
        let result = try #require(runTool("/usr/bin/git", arguments, timeout: 10,
                                          environment: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "PATH": "/usr/bin:/bin"]))
        try #require(result.status == 0, Comment(rawValue: result.err))
        return result.out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fakeTools(in root: URL) throws -> ToolPaths {
        for name in ["git", "gh"] { try executable("#!/bin/sh\nexit 0", at: root.appendingPathComponent(name)) }
        return ToolPaths(roots: [root.path])
    }

    private func executable(_ text: String, at url: URL) throws {
        try Data((text + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("task-clone-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }
}

private func commandOK(_ out: String) -> CommandResult {
    CommandResult(status: 0, out: out, err: "")
}
