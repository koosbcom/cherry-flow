import CherryCore
import Foundation

let cloneUsage = """
cherry-flow clone create --card <id> --repo <owner/repo> [--run <id>] [--read <owner/repo> ...]
cherry-flow clone remove --card <id>
cherry-flow clone sweep [--keep <id> ...]
"""

/// The dispatcher waits for a sweep and stops it after 5 minutes. Ending sooner means no removal is cut off halfway.
private let cloneSweepTime: TimeInterval = 120

private enum CloneAction: String {
    case create, remove, sweep

    var options: Set<String> {
        switch self {
        case .create: ["--card", "--repo", "--run", "--read", "--root"]
        case .remove: ["--card", "--root"]
        case .sweep: ["--keep", "--root"]
        }
    }
}

public func runCloneCommand(_ args: [String], tools: ToolPaths = ToolPaths(), cloneRunner: CloneRunner = runCloneTool,
                            removalRunner: CommandRunner? = nil) -> (code: Int32, output: String) {
    guard args.first == "clone" else { return (2, cloneUsage) }
    let command = args.dropFirst()
    let help = ["--help", "-h", "help"]
    if command.count == 1, let word = command.first, help.contains(word) { return (0, cloneUsage) }

    guard let word = command.first, let action = CloneAction(rawValue: word) else { return (2, cloneUsage) }
    let arguments = command.dropFirst()
    if arguments.count == 1, let word = arguments.first, help.contains(word) { return (0, cloneUsage) }
    let allowed = action.options.union(["--tool-root"])
    guard let options = cloneOptions(arguments, allowed: allowed) else { return (2, cloneUsage) }

    // Offline runs can point both Git tools at the same isolated directory.
    let cloneTools: ToolPaths
    if let path = options["--tool-root"]?.first {
        guard path.hasPrefix("/"), !path.contains("\0") else { return (2, cloneUsage) }
        cloneTools = ToolPaths(roots: [path])
    } else {
        cloneTools = tools
    }

    var root = defaultCloneRoot
    if let path = options["--root"]?.first {
        guard path.hasPrefix("/"), !path.contains("\0") else { return (2, cloneUsage) }
        root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        guard root.path != "/" else { return (2, cloneUsage) }
    }
    switch action {
    case .create:
        guard let card = options["--card"]?.first, validCloneID(card),
              let repo = options["--repo"]?.first else { return (2, cloneUsage) }
        let run = options["--run"]?.first
        if let run, !validCloneID(run) { return (2, cloneUsage) }
        return createTaskClones(card: card, run: run, repo: repo, reads: options["--read"] ?? [], root: root, tools: cloneTools, runner: cloneRunner)
    case .remove:
        guard let card = options["--card"]?.first, validCloneID(card) else { return (2, cloneUsage) }
        return cleanupTaskClones(root: root, card: card, keep: [], tools: cloneTools, runner: removalRunner)
    case .sweep:
        let keep = options["--keep"] ?? []
        guard keep.allSatisfy(validCloneID) else { return (2, cloneUsage) }
        return cleanupTaskClones(root: root, card: nil, keep: keep, tools: cloneTools, runner: removalRunner)
    }
}

private func cloneOptions(_ args: ArraySlice<String>, allowed: Set<String>) -> [String: [String]]? {
    var options: [String: [String]] = [:]
    var tokens = args.makeIterator()
    while let option = tokens.next() {
        guard allowed.contains(option), let value = tokens.next(), !value.isEmpty, !value.hasPrefix("--"),
              options[option] == nil || option == "--read" || option == "--keep" else { return nil }
        options[option, default: []].append(value)
    }
    return options
}

private func createTaskClones(card: String, run: String?, repo: String, reads: [String], root: URL, tools: ToolPaths,
                              runner: CloneRunner) -> (code: Int32, output: String) {
    var issues: [String] = []
    func clone(_ kind: CloneKind, _ repo: String) -> CloneResult {
        createClone(kind: kind, repo: repo, root: root, tools: tools, runner: runner) { preflight in
            for issue in preflight where !issue.blocksClone && !issues.contains(issue.message) {
                issues.append(issue.message)
            }
        }
    }

    let status: String
    let path: String?
    switch clone(.task(card: card, run: run), repo) {
    case .created(let url): (status, path) = ("created", url.path)
    case .reused(let url): (status, path) = ("reused", url.path)
    case .failed(let issue):
        (status, path) = ("failed", nil)
        issues.append(issue)
    }

    var readPaths: [String: String] = [:]
    var seen = Set<String>()
    for read in reads where seen.insert(read).inserted {
        switch clone(.read(card: card), read) {
        case .created(let url), .reused(let url): readPaths[read] = url.path
        case .failed(let issue): issues.append("\(read): \(issue)")
        }
    }
    return cloneJSON(["status": status, "path": path.map { $0 as Any } ?? NSNull(), "read": readPaths, "issues": issues], code: path == nil ? 1 : 0)
}

private func cleanupTaskClones(root: URL, card: String?, keep: [String], tools: ToolPaths,
                               runner: CommandRunner?) -> (code: Int32, output: String) {
    var environment = tools.childEnvironment()
    environment["SSH_ASKPASS_REQUIRE"] = "never"
    let runner = runner ?? CloneCleanupRunner(environment: environment)

    let results: [CloneRemoval]
    do {
        if let card {
            // Read-only clones sort first. After a failure the card's own clone stays, because the dispatcher still sends its agent there.
            var done: [CloneRemoval] = []
            for path in try taskCloneFolders(root: root, cards: [card]) {
                let result = removeClone(path: path, root: root.path, tools: tools, runner: runner)
                done.append(result)
                if cloneNext(result) == .retry { break }
            }
            results = done
        } else {
            let active = Set(try taskCloneFolders(root: root, cards: keep))
            results = sweepClones(root: root.path, prefixes: taskClonePrefixes, tools: tools, runner: runner, active: active,
                                  until: Date().addingTimeInterval(cloneSweepTime))
        }
    } catch {
        results = [.failed(path: root.path, error: error.localizedDescription)]
    }
    return cleanupJSON(results)
}

private func taskCloneFolders(root: URL, cards: [String]) throws -> [String] {
    guard !cards.isEmpty else { return [] }
    let prefixes = cards.flatMap { card in taskClonePrefixes.map { "\($0)\(card)-" } }
    do {
        return try FileManager.default.contentsOfDirectory(atPath: root.path).sorted().compactMap { name in
            guard prefixes.contains(where: { name.hasPrefix($0) }) else { return nil }
            return root.appendingPathComponent(name).path
        }
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        return []
    }
}

private func cleanupJSON(_ results: [CloneRemoval]) -> (code: Int32, output: String) {
    var notes: [String] = []
    var code: Int32 = 0
    let entries: [[String: Any]] = results.map { result in
        switch cloneNext(result) {
        case .note(let note): notes.append(note)
        case .retry: code = 1
        case .finished: break
        }
        switch result {
        case .removed(let path): return ["status": "removed", "path": path]
        case .absent(let path): return ["status": "absent", "path": path]
        case .notOurs(let path): return ["status": "notOurs", "path": path]
        case .unsent(let path, let files, let commits, let stashes, let tags):
            var entry: [String: Any] = ["status": "unsent", "path": path, "files": files, "commits": commits, "stashes": stashes]
            if !tags.isEmpty { entry["tags"] = tags }
            return entry
        case .failed(let path, let error): return ["status": "failed", "path": path, "error": error]
        }
    }
    let note: Any = notes.isEmpty ? NSNull() : notes.joined(separator: "\n\n")
    return cloneJSON(["results": entries, "note": note], code: code)
}

private func cloneJSON(_ object: [String: Any], code: Int32) -> (code: Int32, output: String) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
        return (1, #"{"error":"Could not encode clone result."}"#)
    }
    return (code, String(decoding: data, as: UTF8.self))
}
