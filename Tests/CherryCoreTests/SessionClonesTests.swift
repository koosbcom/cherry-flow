import Foundation
import Testing
import CherryCore

@Suite struct SessionClonesTests {
    private let root = URL(fileURLWithPath: "/tmp/session-clones", isDirectory: true)
    private let repos = ["owner/x", "owner/y"]

    @Test func reposComeFromTheProjectList() {
        var step = ProjectStep9()
        let pick = ResolvedPick(provider: "sample", model: "sample")
        let oldRepo = AddedRepo(business: "Example", t3Project: "old-project", localPath: "/tmp/old-x", baseBranch: "main",
                               requireCi: false, builder: pick, verifier: pick)
        step.added = AddedProject(business: "Example", wip: 1, repos: ["old/x": oldRepo])
        #expect(sessionCloneRepos(step: step).isEmpty)
        step.githubRepos = []
        #expect(sessionCloneRepos(step: step).isEmpty)
        step.githubRepos = repos
        #expect(sessionCloneRepos(step: step) == repos)
    }

    @Test func startsEndsAndChangesProject() {
        let paths = sessionClonePlan(kind: .interview, id: "draft-1", repos: repos, root: root)
        #expect(paths.map(\.repo) == repos)
        #expect(paths.map(\.path.lastPathComponent) == ["cf-interview-draft-1-owner-x", "cf-interview-draft-1-owner-y"])
        let started = sessionCloneActions(event: .started(.interview, "draft-1", repos), root: root)
        #expect(started == repos.map { .create(.interview, "draft-1", $0) })
        let ended = sessionCloneActions(event: .ended(.interview, "draft-1"), root: root, previousRepos: repos)
        #expect(ended == paths.map { .remove($0.path.path) })
        let changed = sessionCloneActions(event: .projectChanged(.interview, "draft-1", ["other/z"]), root: root, previousRepos: repos)
        #expect(changed == ended + [.create(.interview, "draft-1", "other/z")])
    }

    @Test func sweepListsOnlySessionPrefixesAndKeepsOpenPaths() {
        let open = [SessionKey(kind: .chat, id: "open-1", repos: repos), SessionKey(kind: .planner, id: "plan-1", repos: ["other/z"])]
        #expect(sessionCloneActions(event: .appLaunched(open: open), root: root) == [
            .sweep(prefixes: sessionClonePrefixes, active: [
                root.appendingPathComponent("cf-chat-open-1-owner-x").path,
                root.appendingPathComponent("cf-chat-open-1-owner-y").path,
                root.appendingPathComponent("cf-planner-plan-1-other-z").path
            ])
        ])
    }

    @Test func realGitClonesAndSweepsOnlyClosedReadOnlySessions() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("session-clones-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let tools = try prepareRemote(in: workspace)
        let clones = workspace.appendingPathComponent("clones", isDirectory: true)
        let cleanupRunner = ProcessRunner(environment: gitEnvironment)
        let runner = SessionCloneRunner(root: clones, tools: tools, cleanupRunner: cleanupRunner)
        let start = sessionCloneActions(event: .started(.interview, "draft-1", ["owner/unavailable", "owner/x"]), root: clones)
        let result = await withCoreText({ key, table in
            table == "SessionClones" ? "Sessão sem o código de %@. %@" : key
        }) {
            await runner.run(start)
        }
        let interview = try #require(result.paths.first?.path)
        #expect(interview.lastPathComponent == "cf-interview-draft-1-owner-x")
        #expect(try git(["-C", interview.path, "rev-parse", "--is-shallow-repository"], in: workspace).out == "true\n")
        #expect(result.paths.map(\.repo) == ["owner/x"])
        #expect(result.messages.count == 1)
        #expect(result.messages.first?.hasPrefix("Sessão sem o código de owner/unavailable.") == true)
        let end = sessionCloneActions(event: .ended(.interview, "draft-1"), root: clones, previousRepos: ["owner/x"])
        #expect(await runner.run(end).removals == [.removed(path: interview.path)])
        #expect(!FileManager.default.fileExists(atPath: interview.path))

        let active = SessionKey(kind: .chat, id: "open", repos: ["owner/x"])
        let leftovers = await runner.run([.create(.chat, "closed", "owner/x"), .create(.chat, active.id, "owner/x")])
        let closedPath = try #require(leftovers.paths.first?.path)
        let activePath = try #require(leftovers.paths.last?.path)
        #expect(leftovers.paths.count == 2)
        let task = clones.appendingPathComponent("cf-task-running-owner-x")
        let read = clones.appendingPathComponent("cf-read-running-owner-x")
        for path in [task, read] { _ = try git(["clone", "fixture.git", path.path], in: workspace) }
        let cleanup = sessionCloneActions(event: .appLaunched(open: [active]), root: clones)
        #expect(await runner.run(cleanup).removals == [.removed(path: closedPath.path)])
        #expect(!FileManager.default.fileExists(atPath: closedPath.path))
        #expect(await runner.run([.remove(task.path), .sweep(prefixes: taskClonePrefixes, active: [])]).removals == [
            .notOurs(path: task.path)
        ])
        let expectedHead = try git(["-C", "fixture.git", "rev-parse", "HEAD"], in: workspace).out
        for path in [activePath, task, read] {
            #expect(try git(["-C", path.path, "rev-parse", "HEAD"], in: workspace).out == expectedHead)
            #expect(try git(["-C", path.path, "status", "--porcelain"], in: workspace).out.isEmpty)
        }
    }

    @Test func promptLineIsListedAsMachineRead() throws {
        let source = packageRoot.appendingPathComponent("Sources/CherryCore/SessionClones.swift")
        let lines = try String(contentsOf: source, encoding: .utf8).components(separatedBy: .newlines)
        #expect(untranslatedSentences(in: lines, allow: "SessionClones").isEmpty)
    }

    private func prepareRemote(in workspace: URL) throws -> ToolPaths {
        _ = try git(["init", "-b", "main", "source"], in: workspace)
        _ = try git(["-C", "source", "-c", "user.name=Fixture", "-c", "user.email=fixture@localhost",
                     "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Initial commit"], in: workspace)
        _ = try git(["clone", "--bare", "source", "fixture.git"], in: workspace)

        let gh = workspace.appendingPathComponent("gh")
        try Data((#"""
        #!/bin/sh
        if [ "$1" = auth ] && [ "$2" = status ]; then exit 0; fi
        [ "$1" = repo ] && [ "$2" = clone ] && [ "$3" = owner/x ] || exit 1
        origin="https://github.com/$3.git"
        destination="$4"
        remote="file://${0%/*}/fixture.git"
        shift 4
        [ "$1" = --no-upstream ] && [ "$2" = -- ] || exit 2
        shift 2
        export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
        git clone "$@" "$remote" "$destination" &&
        git -C "$destination" config --local "url.$remote.insteadOf" "$origin" &&
        git -C "$destination" remote set-url origin "$origin"
        """# + "\n").utf8).write(to: gh)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gh.path)
        return ToolPaths(roots: [workspace.path, "/usr/bin"])
    }

    private var gitEnvironment: [String: String] {
        ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_ALLOW_PROTOCOL": "file", "PATH": "/usr/bin:/bin"]
    }

    private func git(_ args: [String], in workspace: URL) throws -> CommandResult {
        let runner = ProcessRunner(environment: gitEnvironment)
        let result = runner.run(["/usr/bin/git"] + args, in: workspace)
        try #require(result.status == 0, Comment(rawValue: result.err))
        return result
    }
}
