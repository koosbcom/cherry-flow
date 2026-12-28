import Foundation
import Testing
@testable import CherryCore

@Suite struct CloneRemovalTests {
    @Test("S3 a pushed branch can be removed while the PR is open") func pushedBranch() throws {
        try withClones { fixture in
            let clone = try fixture.clone("cf-task-pushed")
            try fixture.git(["checkout", "-qb", "feature"], in: clone)
            try fixture.commit(in: clone)
            // The PR head is on the remote, but main has not merged it.
            try fixture.git(["push", "origin", "feature"], in: clone)
            #expect(fixture.remove(clone) == .removed(path: clone.path))
            #expect(!fixture.exists(clone))
        }
    }

    @Test("S3 an untracked file keeps the clone and gives the card a note") func untrackedFile() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.write("draft.txt", in: clone)
            let result = fixture.remove(clone)
            #expect(result == .unsent(path: clone.path, files: ["?? draft.txt"], commits: [], stashes: []))
            #expect(fixture.exists(clone.appendingPathComponent("draft.txt")))
            guard case .note(let note) = cloneNext(result) else {
                Issue.record("Expected a card note")
                return
            }
            #expect(note.contains(clone.path))
            #expect(note.contains("draft.txt"))
        }
    }

    @Test("an untracked folder keeps the clone and is reported once, not file by file") func untrackedFolder() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try FileManager.default.createDirectory(at: clone.appendingPathComponent("scratch"), withIntermediateDirectories: true)
            for name in ["one.txt", "two.txt", "three.txt"] { try fixture.write("scratch/\(name)", in: clone) }
            #expect(fixture.remove(clone) == .unsent(path: clone.path, files: ["?? scratch/"], commits: [], stashes: []))
            #expect(fixture.exists(clone.appendingPathComponent("scratch/two.txt")))
        }
    }

    @Test("S3 unpushed commits keep the clone", arguments: ["main", "no-upstream", "other-branch"])
    func localCommit(branch: String) throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            if branch != "main" { try fixture.git(["checkout", "-qb", branch], in: clone) }
            try fixture.commit(in: clone)
            if branch == "other-branch" { try fixture.git(["checkout", "-q", "main"], in: clone) }
            guard case .unsent(let path, let files, let commits, let stashes, _) = fixture.remove(clone) else {
                Issue.record("Expected the local commit to keep the clone")
                return
            }
            #expect(path == clone.path)
            #expect(files.isEmpty && stashes.isEmpty && commits.count == 1)
            #expect(fixture.exists(clone))
        }
    }

    @Test("S3 a stash keeps the clone") func stash() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.write("draft.txt", in: clone)
            try fixture.git(["stash", "push", "-u", "-m", "draft"], in: clone)
            guard case .unsent(_, let files, let commits, let stashes, _) = fixture.remove(clone) else {
                Issue.record("Expected the stash to keep the clone")
                return
            }
            #expect(files.isEmpty && commits.isEmpty && stashes.count == 1)
            #expect(stashes.first?.contains("draft") == true)
            #expect(fixture.exists(clone))
        }
    }

    @Test("S3 index flags that hide edits keep the clone") func hiddenEdits() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.git(["update-index", "--assume-unchanged", ".gitignore"], in: clone)
            try fixture.write(".gitignore", in: clone)
            #expect(fixture.remove(clone) == .unsent(path: clone.path, files: ["assume-unchanged .gitignore"], commits: [], stashes: []))
            #expect(fixture.exists(clone))
        }
    }

    @Test("S3 ignored build output does not keep the clone") func ignoredFiles() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            let build = clone.appendingPathComponent(".build", isDirectory: true)
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: false)
            try fixture.write("out.o", in: build)
            #expect(fixture.remove(clone) == .removed(path: clone.path))
            #expect(fixture.remove(clone) == .absent(path: clone.path))
        }
    }

    @Test("S3 only direct cf- clones can be removed") func ownership() throws {
        try withClones { fixture in
            let outside = try fixture.clone("cf-task-outside", in: fixture.root.deletingLastPathComponent())
            let link = fixture.root.appendingPathComponent("cf-task-link")
            let dangling = fixture.root.appendingPathComponent("cf-task-dangling")
            let wrongPrefix = try fixture.clone("task-unmanaged")
            let nested = try fixture.clone("cf-task-nested", in: wrongPrefix)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: outside.appendingPathComponent("missing"))
            for folder in [outside, link, dangling, wrongPrefix, nested] {
                #expect(fixture.remove(folder) == .notOurs(path: folder.path))
            }
            #expect(fixture.exists(outside))
            #expect(fixture.exists(nested))
        }
    }

    @Test("S4 sweep keeps dirty and active clones and removes two clean leftovers") func sweepsLeftovers() throws {
        try withClones { fixture in
            let interview = try fixture.clone("cf-interview-leftover")
            let planner = try fixture.clone("cf-planner-leftover")
            let dirty = try fixture.clone("cf-chat-dirty")
            let active = try fixture.clone("cf-chat-active")
            let link = fixture.root.appendingPathComponent("cf-chat-link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: active)
            try fixture.write("draft.txt", in: dirty)
            let results = fixture.sweep(sessionClonePrefixes, active: [active.path + "/"])
            #expect(results.count == 3)
            #expect(results.contains(.removed(path: interview.path)))
            #expect(results.contains(.removed(path: planner.path)))
            #expect(results.contains(.unsent(path: dirty.path, files: ["?? draft.txt"], commits: [], stashes: [])))
            #expect(!fixture.exists(interview))
            #expect(!fixture.exists(planner))
            #expect(fixture.exists(dirty) && fixture.exists(active) && fixture.exists(link))
        }
    }

    @Test("S4 empty and session-only prefix lists preserve clean task and read clones") func limitsSweep() throws {
        try withClones { fixture in
            let task = try fixture.clone("cf-task-active")
            let read = try fixture.clone("cf-read-active")
            let chat = try fixture.clone("cf-chat-leftover")
            #expect(fixture.sweep([]).isEmpty)
            #expect(fixture.exists(chat))
            #expect(fixture.sweep(sessionClonePrefixes) == [.removed(path: chat.path)])
            #expect(fixture.exists(task) && fixture.exists(read))
        }
    }

    @Test("S3 a failed fetch keeps the clone even if the tracking ref was current") func fetchFailure() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.git(["remote", "set-url", "origin", "../missing.git"], in: clone)
            guard case .failed(let path, _) = fixture.remove(clone) else {
                Issue.record("Expected a failed fetch")
                return
            }
            #expect(path == clone.path)
            #expect(fixture.exists(clone))
        }
    }

    @Test("S3 a deleted remote branch cannot make a local commit look pushed") func staleTrackingRef() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.git(["checkout", "-qb", "feature"], in: clone)
            try fixture.commit(in: clone)
            try fixture.git(["push", "origin", "feature"], in: clone)
            try fixture.git(["branch", "-D", "feature"], in: fixture.remote)
            guard case .unsent(_, _, let commits, _, _) = fixture.remove(clone) else {
                Issue.record("Expected the stale tracking ref to be pruned")
                return
            }
            #expect(commits.count == 1)
            #expect(fixture.exists(clone))
        }
    }

    @Test("a merged PR whose branch was deleted does not keep the clone") func mergedPullRequest() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.git(["checkout", "-qb", "feature"], in: clone)
            try fixture.commit(in: clone)
            // GitHub keeps a PR's commits under refs/pull after the branch goes.
            try fixture.git(["push", "origin", "feature", "feature:refs/pull/7/head"], in: clone)
            try fixture.git(["branch", "-D", "feature"], in: fixture.remote)
            #expect(fixture.remove(clone) == .removed(path: clone.path))
        }
    }

    @Test("a commit made after the PR's last push still keeps the clone") func commitAfterPullRequest() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.git(["checkout", "-qb", "feature"], in: clone)
            try fixture.commit(in: clone)
            try fixture.git(["push", "origin", "feature:refs/pull/7/head"], in: clone)
            try fixture.commit(in: clone)
            guard case .unsent(_, _, let commits, _, _) = fixture.remove(clone) else {
                Issue.record("Expected the later commit to keep the clone")
                return
            }
            #expect(commits.count == 1)
            #expect(fixture.exists(clone))
        }
    }

    @Test("a kept clone loses its ignored build output and nothing else") func keptCloneLosesBuildOutput() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            let outside = fixture.root.deletingLastPathComponent().appendingPathComponent("shared")
            // `.build` is ignored; `dist` is not, so it could be the agent's work.
            for folder in [outside, clone.appendingPathComponent(".build"), clone.appendingPathComponent("tool/.build"), clone.appendingPathComponent("dist")] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try fixture.write("output.txt", in: folder)
            }
            try fixture.write(".env.local", in: clone)
            try ".env.local\nnode_modules\n".write(to: clone.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: clone.appendingPathComponent("node_modules"), withDestinationURL: outside)
            guard case .unsent = fixture.remove(clone) else {
                Issue.record("Expected the untracked folder to keep the clone")
                return
            }
            #expect(!fixture.exists(clone.appendingPathComponent(".build")))
            #expect(!fixture.exists(clone.appendingPathComponent("tool/.build")))
            #expect(fixture.exists(clone.appendingPathComponent("dist/output.txt")))
            #expect(fixture.exists(clone.appendingPathComponent(".env.local")))
            #expect(fixture.exists(outside.appendingPathComponent("output.txt")))
        }
    }

    /// The three ways a reviewer copies the repo into its clone to compare or build it.
    private func reviewCopies(_ fixture: CloneFixture, in clone: URL) throws -> [URL] {
        try fixture.git(["worktree", "add", "-q", "--detach", ".review-worktree", "HEAD"], in: clone)
        try fixture.git(["clone", "-q", ".", ".review-clone"], in: clone)
        let copies = [".review-worktree", ".review-clone", ".review-files"].map { clone.appendingPathComponent($0) }
        try FileManager.default.createDirectory(at: copies[2], withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: clone.appendingPathComponent(".gitignore"), to: copies[2].appendingPathComponent(".gitignore"))
        for copy in copies {
            try FileManager.default.createDirectory(at: copy.appendingPathComponent(".build"), withIntermediateDirectories: false)
            try fixture.write("output.o", in: copy.appendingPathComponent(".build"))
        }
        return copies
    }

    @Test("a reviewer's unchanged copies of the repo do not keep the clone") func reviewCopiesAreNoWork() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            _ = try reviewCopies(fixture, in: clone)
            #expect(fixture.remove(clone) == .removed(path: clone.path))
        }
    }

    @Test("a changed copy keeps the clone and loses its build output", arguments: 0..<3) func changedReviewCopy(_ index: Int) throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            let copies = try reviewCopies(fixture, in: clone)
            try fixture.write("finding.txt", in: copies[index])
            guard case .unsent(_, let files, _, _, _) = fixture.remove(clone) else {
                Issue.record("Expected the changed copy to keep the clone")
                return
            }
            #expect(files == ["?? \(copies[index].lastPathComponent)/"])
            #expect(fixture.exists(copies[index].appendingPathComponent("finding.txt")))
            for copy in copies { #expect(!fixture.exists(copy.appendingPathComponent(".build"))) }
        }
    }

    @Test("a commit or stash only a copy holds keeps the clone", arguments: ["worktree", "clone", "stash"]) func commitInReviewCopy(_ kind: String) throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            _ = try reviewCopies(fixture, in: clone)
            let copy = clone.appendingPathComponent(kind == "worktree" ? ".review-worktree" : ".review-clone")
            if kind == "stash" {
                try fixture.write(".gitignore", in: copy)
                try fixture.git(["stash", "-q"], in: copy)
            } else {
                try fixture.commit(in: copy)
            }
            guard case .unsent = fixture.remove(clone) else {
                Issue.record("Expected the copy's own work to keep the clone")
                return
            }
            #expect(fixture.exists(copy))
        }
    }

    @Test("a sweep starts no new removal after its time is up") func sweepTimeLimit() throws {
        try withClones { fixture in
            let clone = try fixture.clone("cf-task-old")
            #expect(sweepClones(root: fixture.root.path, prefixes: taskClonePrefixes, tools: fixture.tools, runner: fixture.runner,
                                active: [], until: .distantPast).isEmpty)
            #expect(fixture.exists(clone))
        }
    }

    @Test("S3 detached HEAD commits keep the clone") func detachedCommit() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.git(["checkout", "--detach"], in: clone)
            try fixture.commit(in: clone)
            guard case .unsent(_, _, let commits, _, _) = fixture.remove(clone) else {
                Issue.record("Expected the detached commit to keep the clone")
                return
            }
            #expect(commits.count == 1)
            #expect(fixture.exists(clone))
        }
    }

    @Test("S3 a tag-only commit keeps the clone until it reaches origin") func tagOnlyCommit() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.git(["checkout", "--detach"], in: clone)
            try fixture.commit(in: clone)
            try fixture.git(["-c", "tag.gpgSign=false", "tag", "-a", "draft", "-m", "Draft"], in: clone)
            try fixture.git(["checkout", "main"], in: clone)

            let result = fixture.remove(clone)
            guard case .unsent(_, let files, let commits, let stashes, _) = result else {
                Issue.record("Expected the tag-only commit to keep the clone")
                return
            }
            #expect(files.isEmpty && stashes.isEmpty && commits.count == 1)
            #expect(fixture.exists(clone))
            guard case .note = cloneNext(result) else {
                Issue.record("Expected a card note")
                return
            }

            try fixture.git(["push", "origin", "refs/tags/draft"], in: clone)
            #expect(fixture.remove(clone) == .removed(path: clone.path))
            #expect(!fixture.exists(clone))
        }
    }

    @Test("S3 an unpublished annotated tag on a pushed commit keeps the clone") func unpublishedTag() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            try fixture.git(["-c", "tag.gpgSign=false", "tag", "-a", "draft", "-m", "Local annotation"], in: clone)

            let result = fixture.remove(clone)
            #expect(fixture.exists(clone))
            guard case .note(let note) = cloneNext(result) else {
                Issue.record("Expected a card note for the unpublished tag")
                return
            }
            #expect(note.contains("Unpushed tags (1): draft"))

            try fixture.git(["push", "origin", "refs/tags/draft"], in: clone)
            #expect(fixture.remove(clone) == .removed(path: clone.path))
            #expect(!fixture.exists(clone))
        }
    }

    @Test("a read-only clone goes without downloading its origin again", .serialized, arguments: ["cf-read-CARD-42-example-docs", "cf-chat-leftover"])
    func readOnlyWithoutFetch(name: String) throws {
        try withClones { fixture in
            // Tags that came with the clone are not work of its own.
            try fixture.git(["-c", "tag.gpgSign=false", "tag", "-a", "v1", "-m", "First"], in: fixture.remote)
            let clone = try fixture.clone(name)
            let runner = RecordingRunner(inner: fixture.runner)
            let result = removeClone(path: clone.path, root: fixture.root.path, tools: fixture.tools, runner: runner)
            #expect(result == .removed(path: clone.path))
            #expect(!runner.commands.contains { $0.contains("fetch") })
            #expect(!fixture.exists(clone))
        }
    }

    @Test("a read-only clone with work of its own is kept", .serialized, arguments: ["file", "commit", "detached", "stash", "tag"])
    func readOnlyWithWork(kind: String) throws {
        try withClones { fixture in
            let clone = try fixture.clone("cf-read-CARD-42-example-docs")
            switch kind {
            case "file": try fixture.write("draft.txt", in: clone)
            case "commit": try fixture.commit(in: clone)
            case "detached":
                try fixture.git(["checkout", "--detach"], in: clone)
                try fixture.commit(in: clone)
            case "stash":
                try fixture.write("draft.txt", in: clone)
                try fixture.git(["stash", "push", "-u", "-m", "draft"], in: clone)
            default: try fixture.git(["-c", "tag.gpgSign=false", "tag", "-a", "draft", "-m", "Draft"], in: clone)
            }
            guard case .unsent = fixture.remove(clone) else {
                Issue.record("Expected the \(kind) to keep the clone")
                return
            }
            #expect(fixture.exists(clone))
        }
    }

    @Test("a git fetch that never ends is stopped and keeps the clone") func hangingFetch() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            let git = try fixture.fakeGit("sleep 7.43")
            let began = Date()
            let result = removeClone(path: clone.path, root: fixture.root.path, tools: ToolPaths(roots: [git.path]),
                                     runner: CloneCleanupRunner(timeout: 0.5))
            #expect(result == .failed(path: clone.path, error: "git fetch timed out"))
            #expect(Date().timeIntervalSince(began) < 5)
            #expect(cloneNext(result) == .retry)
            #expect(fixture.exists(clone.appendingPathComponent(".gitignore")))
            #expect(runTool("/bin/sh", ["-c", "ps -eo args | grep '[s]leep 7.43' || true"], timeout: 2)?.out == "")
        }
    }

    @Test("git output that may be cut off keeps the clone") func cutOffOutput() throws {
        try withClones { fixture in
            let clone = try fixture.clone()
            // What git started still holds the output open after git itself ended.
            let git = try fixture.fakeGit("(sleep 9 &); exit 0")
            let result = removeClone(path: clone.path, root: fixture.root.path, tools: ToolPaths(roots: [git.path]),
                                     runner: CloneCleanupRunner(timeout: 4))
            #expect(result == .failed(path: clone.path, error: "git fetch timed out"))
            #expect(fixture.exists(clone))
        }
    }

    @Test("the limited runner still removes a clean clone and keeps unsent work") func limitedRunner() throws {
        try withClones { fixture in
            // On Linux, Foundation can miss a program's end until another one started at the same moment ends too. The dispatcher
            // tries a removal that timed out again, so this does the same.
            let runner = CloneCleanupRunner(timeout: 15)
            func remove(_ clone: URL) -> CloneRemoval {
                var result = CloneRemoval.notOurs(path: clone.path)
                for _ in 0..<4 {
                    result = removeClone(path: clone.path, root: fixture.root.path, tools: fixture.tools, runner: runner)
                    guard case .failed(_, let error) = result, error.hasSuffix("timed out") else { break }
                }
                return result
            }
            let clean = try fixture.clone("cf-task-clean"), draft = try fixture.clone("cf-task-draft")
            try fixture.write("draft.txt", in: draft)
            #expect(remove(clean) == .removed(path: clean.path))
            #expect(remove(draft) == .unsent(path: draft.path, files: ["?? draft.txt"], commits: [], stashes: []))
            #expect(fixture.exists(draft))
        }
    }
}

private func withClones(_ body: (CloneFixture) throws -> Void) throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("clone-removal-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temp) }
    try body(CloneFixture(temp: temp))
}

private final class RecordingRunner: CommandRunner, @unchecked Sendable {
    let inner: ProcessRunner
    var commands: [[String]] = []
    init(inner: ProcessRunner) { self.inner = inner }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return inner.run(args, in: dir)
    }
}

private struct CloneFixture {
    let root: URL
    let remote: URL
    let tools = ToolPaths()
    let runner = ProcessRunner()

    init(temp: URL) throws {
        root = temp.appendingPathComponent("clones")
        remote = temp.appendingPathComponent("origin.git")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try git(["init", "-q", "--bare", "-b", "main", remote.path], in: temp)
        let seed = temp.appendingPathComponent("seed")
        try git(["init", "-q", "-b", "main", seed.path], in: temp)
        try write(".gitignore", in: seed, text: ".build/\n")
        try git(["add", ".gitignore"], in: seed)
        try git(["commit", "-qm", "Initial commit"], in: seed)
        try git(["push", remote.path, "main"], in: seed)
    }

    func clone(_ name: String = "cf-task-storefront", in parent: URL? = nil) throws -> URL {
        let folder = (parent ?? root).appendingPathComponent(name)
        try git(["clone", "-q", remote.path, folder.path], in: root)
        return folder
    }

    /// A folder with a `git` that only runs `script`.
    func fakeGit(_ script: String) throws -> URL {
        let folder = root.deletingLastPathComponent().appendingPathComponent("fake-tools")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let git = folder.appendingPathComponent("git")
        try "#!/bin/sh\n\(script)\n".write(to: git, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: git.path)
        return folder
    }

    func git(_ args: [String], in dir: URL) throws {
        let command = try #require(tools.git)
        let result = runner.run([command, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                 "-c", "commit.gpgSign=false"] + args, in: dir)
        try #require(result.status == 0, "\(args): \(result.err)")
    }

    func commit(in dir: URL) throws {
        try git(["commit", "-q", "--allow-empty", "-m", "Add saved cart"], in: dir)
    }

    func write(_ name: String, in dir: URL, text: String = "draft\n") throws {
        try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func exists(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.path)
    }

    func remove(_ folder: URL) -> CloneRemoval {
        removeClone(path: folder.path, root: root.path, tools: tools, runner: runner)
    }

    func sweep(_ prefixes: [String], active: Set<String> = []) -> [CloneRemoval] {
        sweepClones(root: root.path, prefixes: prefixes, tools: tools, runner: runner, active: active)
    }
}
