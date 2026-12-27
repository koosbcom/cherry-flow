import Foundation

public enum CloneRemoval: Equatable, Sendable {
    case removed(path: String)
    case absent(path: String)
    case unsent(path: String, files: [String], commits: [String], stashes: [String], tags: [String] = [])
    case notOurs(path: String)
    case failed(path: String, error: String)
}

public let sessionClonePrefixes = ["cf-interview-", "cf-planner-", "cf-chat-"]
public let taskClonePrefixes = ["cf-task-", "cf-read-"]
/// Shallow clones an agent only reads.
private let readOnlyClonePrefixes = sessionClonePrefixes + ["cf-read-"]
/// Folders a build or an install makes again. They go from a kept clone only when git ignores them too.
private let buildOutputNames: Set<String> = [".build", "DerivedData", "node_modules", "target", "build", "dist", ".gradle", ".next", ".turbo", ".venv"]

#if os(macOS) || os(Linux)
/// Runs the cleanup's git commands with a limit: a `git fetch` that never ended once held up every card.
/// Output that may be cut off counts as a failure, because an empty answer here means nothing is unsent.
public struct CloneCleanupRunner: CommandRunner {
    public var environment: [String: String]?
    public var timeout: TimeInterval
    public init(environment: [String: String]? = nil, timeout: TimeInterval = 60) {
        self.environment = environment; self.timeout = timeout
    }
    public func run(_ args: [String], in dir: URL) -> CommandResult {
        runTool("/usr/bin/env", args, timeout: timeout, environment: environment, in: dir, wholeOutput: true)
            ?? CommandResult(status: 124, out: "", err: "no answer within \(Int(timeout)) seconds")
    }
}
#endif

/// Removes a finished clone after checking what would disappear with it.
public func removeClone(path: String, root: String, tools: ToolPaths, runner: CommandRunner) -> CloneRemoval {
    guard let base = cleanupPath(root), base.path != "/", let folder = cleanupPath(path),
          folder.deletingLastPathComponent().path == base.path, folder.lastPathComponent.hasPrefix("cf-") else {
        return .notOurs(path: path)
    }
    let fs = FileManager.default
    do {
        guard try fs.attributesOfItem(atPath: base.path)[.type] as? FileAttributeType == .typeDirectory,
              let identity = try cloneDirectoryIdentity(folder) else {
            return .notOurs(path: path)
        }
        // A subfolder of another repository or a linked worktree must never count as this clone.
        let gitDir = folder.appendingPathComponent(".git")
        guard (try? cloneDirectoryIdentity(gitDir)) != nil else { return .notOurs(path: path) }
        guard let git = tools.git else { return .failed(path: path, error: "git not found") }
        func runGit(_ args: [String]) -> CommandResult {
            runner.run([git, "--git-dir=.git", "--work-tree=."] + args, in: folder)
        }

        // Nothing is pushed from a read-only clone, so what it came with is enough to tell its own work apart. Fetching every
        // branch of a large repository never fits the time limit.
        let readOnly = readOnlyClonePrefixes.contains { folder.lastPathComponent.hasPrefix($0) }
        // Keep origin's tags separate so fetching cannot overwrite tags created by the task.
        let originTags = "refs/cherry-flow/origin-tags"
        if !readOnly {
            let fetch = runGit(["fetch", "--prune", "--no-tags", "origin",
                                "+refs/heads/*:refs/remotes/origin/*", "+refs/tags/*:\(originTags)/*"])
            guard fetch.status == 0 else { return cloneGitFailure(path, "fetch", fetch) }
        }
        let unsentLog = ["log", "--format=%H", "--branches", "--tags", "HEAD", "--not", "--remotes=origin", "--glob=\(originTags)/*"]
        var log = runGit(unsentLog)
        guard log.status == 0 else { return cloneGitFailure(path, "log", log) }
        if !log.out.isEmpty {
            // GitHub keeps a PR's commits after its branch is deleted, so what a PR holds has been sent.
            let pulls = runGit(["ls-remote", "origin", "refs/pull/*/head"])
            guard pulls.status == 0 else { return cloneGitFailure(path, "ls-remote", pulls) }
            let unsent = Set(log.out.split(whereSeparator: \.isNewline))
            let sent = pulls.out.split(whereSeparator: \.isNewline).compactMap { $0.split(separator: "\t").first }.filter(unsent.contains)
            if !sent.isEmpty {
                log = runGit(unsentLog + sent.map(String.init))
                guard log.status == 0 else { return cloneGitFailure(path, "log", log) }
            }
        }
        // Compare tag objects too. An annotation can be unpublished even when its commit is on origin.
        let localTagRefs = runGit(["for-each-ref", "--format=%(objectname) %(refname:lstrip=2)", "refs/tags"])
        guard localTagRefs.status == 0 else { return cloneGitFailure(path, "for-each-ref", localTagRefs) }
        let publishedTags: Set<Substring>
        if readOnly {
            // The names and ids alone, and only when there is a tag to compare.
            let listed = localTagRefs.out.isEmpty ? localTagRefs : runGit(["ls-remote", "--tags", "--refs", "origin"])
            guard listed.status == 0 else { return cloneGitFailure(path, "ls-remote", listed) }
            publishedTags = Set(listed.out.replacingOccurrences(of: "\trefs/tags/", with: " ").split(separator: "\n"))
        } else {
            let originTagRefs = runGit(["for-each-ref", "--format=%(objectname) %(refname:lstrip=3)", originTags])
            guard originTagRefs.status == 0 else { return cloneGitFailure(path, "for-each-ref", originTagRefs) }
            publishedTags = Set(originTagRefs.out.split(separator: "\n"))
        }
        let tags = localTagRefs.out.split(separator: "\n").filter { !publishedTags.contains($0) }
            .map { String($0.drop(while: { $0 != " " }).dropFirst()) }
        let stash = runGit(["stash", "list"])
        guard stash.status == 0 else { return cloneGitFailure(path, "stash list", stash) }

        let flags = runGit(["ls-files", "-v", "-z"])
        guard flags.status == 0 else { return cloneGitFailure(path, "ls-files", flags) }
        // A new folder counts as one entry. An agent's scratch folder can hold thousands of files, more than the dispatcher can read.
        let status = runGit(["-c", "core.fsmonitor=false", "status", "--porcelain", "-z", "--no-renames",
                             "--untracked-files=normal", "--ignore-submodules=none"])
        guard status.status == 0 else { return cloneGitFailure(path, "status", status) }

        var files = status.out.split(separator: "\0").map(String.init)
        // Git can hide edits to files with these index flags.
        for entry in flags.out.split(separator: "\0") {
            if entry.first == "S" { files.append("skip-worktree \(entry.dropFirst(2))") }
            else if entry.first?.isLowercase == true { files.append("assume-unchanged \(entry.dropFirst(2))") }
        }
        let commits = log.out.split(whereSeparator: \.isNewline).map(String.init)
        let stashes = stash.out.split(whereSeparator: \.isNewline).map(String.init)
        guard files.isEmpty, commits.isEmpty, stashes.isEmpty, tags.isEmpty else {
            // Build output is most of a clone's size and holds no work, so a kept clone stays small.
            let ignored = runGit(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"])
            if ignored.status == 0, try cloneDirectoryIdentity(folder) == identity {
                for entry in ignored.out.split(separator: "\0") where entry.hasSuffix("/") {
                    let output = folder.appendingPathComponent(String(entry.dropLast()), isDirectory: true)
                    if buildOutputNames.contains(output.lastPathComponent) { try? fs.removeItem(at: output) }
                }
            }
            return .unsent(path: path, files: files, commits: commits, stashes: stashes, tags: tags)
        }
        guard try cloneDirectoryIdentity(folder) == identity else { return .notOurs(path: path) }
        try fs.removeItem(at: folder)
        return .removed(path: path)
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        // The clone may have disappeared between enumeration and removal.
        if !fs.fileExists(atPath: folder.path) { return .absent(path: path) }
        return .failed(path: path, error: error.localizedDescription)
    } catch {
        return .failed(path: path, error: error.localizedDescription)
    }
}

public func cloneNext(_ result: CloneRemoval) -> WorktreeNext {
    switch result {
    case .removed, .absent, .notOurs: .finished
    case .unsent(let path, let files, let commits, let stashes, let tags):
        .note(cloneKeptNote(path: path, files: files, commits: commits, stashes: stashes, tags: tags))
    case .failed: .retry
    }
}

/// English because the note is written to the card.
public func cloneKeptNote(path: String, files: [String], commits: [String], stashes: [String], tags: [String] = []) -> String {
    let note = "Cherry Flow kept the local clone `\(path)` because it has work that has not been sent.\n"
        + "Changed files (\(files.count)): \(files.prefix(10).joined(separator: ", "))\n"
        + "Unpushed commits (\(commits.count)): \(commits.prefix(10).joined(separator: ", "))\n"
        + "Stashes (\(stashes.count)): \(stashes.prefix(10).joined(separator: ", "))"
    guard !tags.isEmpty else { return note }
    return note + "\nUnpushed tags (\(tags.count)): \(tags.prefix(10).joined(separator: ", "))"
}

/// An empty allow-list is a caller error and leaves every folder in place. After `until` no other clone is started; the next sweep goes on.
public func sweepClones(root: String, prefixes: [String], tools: ToolPaths, runner: CommandRunner, active: Set<String>,
                        until: Date = .distantFuture) -> [CloneRemoval] {
    guard !prefixes.isEmpty, prefixes.allSatisfy({ !$0.isEmpty }),
          let base = cleanupPath(root), base.path != "/",
          (try? cloneDirectoryIdentity(base)) != nil else { return [] }
    let fs = FileManager.default
    let names: [String]
    do {
        names = try fs.contentsOfDirectory(atPath: base.path)
    } catch {
        return [.failed(path: root, error: error.localizedDescription)]
    }
    let kept = Set(active.compactMap { cleanupPath($0)?.path })
    let activeDirectories = Set(kept.compactMap { try? cloneDirectoryIdentity(URL(fileURLWithPath: $0, isDirectory: true)) })
    return names.sorted().compactMap { name in
        guard Date() < until, name.hasPrefix("cf-"), prefixes.contains(where: { name.hasPrefix($0) }) else { return nil }
        let folder = base.appendingPathComponent(name, isDirectory: true)
        guard !kept.contains(folder.path), let identity = try? cloneDirectoryIdentity(folder),
              !activeDirectories.contains(identity) else { return nil }
        return removeClone(path: folder.path, root: base.path, tools: tools, runner: runner)
    }
}

private func cleanupPath(_ path: String) -> URL? {
    guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
}

private struct CloneDirectoryIdentity: Hashable {
    var device: NSNumber
    var inode: NSNumber
}

private func cloneDirectoryIdentity(_ folder: URL) throws -> CloneDirectoryIdentity? {
    let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory,
          let device = attributes[.systemNumber] as? NSNumber,
          let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
    return CloneDirectoryIdentity(device: device, inode: inode)
}

private func cloneGitFailure(_ path: String, _ command: String, _ result: CommandResult) -> CloneRemoval {
    .failed(path: path, error: result.status == 124 ? "git \(command) timed out" : "git \(command) failed (exit \(result.status))")
}
