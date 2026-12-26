import Foundation
#if canImport(os)
import os
#endif

// The first-run clickable preview: the AI writes screens into a version folder, the engine checks each one stays offline,
// and the versions can be changed, undone, saved and started over. Nothing here draws UI.

// MARK: Screens

/// One screen of a preview, as listed in `telas.json`.
public struct PreviewScreen: Codable, Equatable, Sendable {
    public var file: String
    public var title: String

    public init(file: String, title: String) {
        self.file = file
        self.title = title
    }
}

/// The most screens a preview keeps; the AI is asked for 3 to 6.
public let previewMaxScreens = 6
/// The fewest valid screens that make a preview.
public let previewMinScreens = 3
/// The largest screen file accepted.
public let previewMaxBytes = 512 * 1024

private let screenName = try! NSRegularExpression(pattern: #"^tela-[0-9]{2}\.html$"#)

/// The screens listed in `telas.json` in `folder`, capped at 6. Entries with a file name other than `tela-NN.html` are
/// dropped, so a listed path can never point outside the folder. With `validOnly`, only screens whose file exists and has
/// no `previewProblems` are kept.
public func previewScreens(in folder: URL, validOnly: Bool = true) -> [PreviewScreen] {
    let all = previewManifest(in: folder) ?? []
    guard validOnly else { return all }
    return all.filter { previewFileProblems(folder.appendingPathComponent($0.file)).isEmpty }
}

func previewManifest(in folder: URL) -> [PreviewScreen]? {
    guard let data = try? Data(contentsOf: folder.appendingPathComponent("telas.json")),
          let listed = try? JSONDecoder().decode([PreviewScreen].self, from: data) else { return nil }
    var seen = Set<String>()
    let named = listed.filter { screen in
        let range = NSRange(screen.file.startIndex..., in: screen.file)
        return screenName.firstMatch(in: screen.file, range: range) != nil && seen.insert(screen.file).inserted
    }
    if named.count > previewMaxScreens {
        previewLog("telas.json lists \(named.count) screens; keeping the first \(previewMaxScreens)")
    }
    return Array(named.prefix(previewMaxScreens))
}

// MARK: Offline check

private let previewRefusals: [(NSRegularExpression, String)] = [
    (#"\b(?:src|href|action|poster|srcset)\s*=\s*["']?\s*(?:https?:)?//"#, "links to an external address in src or href"),
    (#"url\(\s*["']?\s*(?:https?:)?//"#, "loads a CSS url() from an external address"),
    (#"@import\s+(?:url\()?\s*["']?\s*(?:https?:)?//"#, "imports CSS from an external address"),
    (#"<script\b[^>]*\bsrc\s*="#, "loads a script file with <script src>"),
    (#"\bfetch\s*\("#, "calls fetch("),
    (#"\bXMLHttpRequest\b"#, "uses XMLHttpRequest"),
    (#"\bWebSocket\b"#, "uses WebSocket"),
    (#"<iframe\b"#, "embeds an <iframe>"),
].map { (try! NSRegularExpression(pattern: $0.0, options: [.caseInsensitive]), $0.1) }

/// Why a screen may not be shown offline; empty when it is self-contained.
public func previewProblems(html: String) -> [String] {
    var problems: [String] = []
    let size = html.utf8.count
    if size > previewMaxBytes { problems.append("is \(size / 1024) KB, over the 512 KB limit") }
    let range = NSRange(html.startIndex..., in: html)
    for (pattern, reason) in previewRefusals where pattern.firstMatch(in: html, range: range) != nil {
        problems.append(reason)
    }
    return problems
}

func previewFileProblems(_ file: URL) -> [String] {
    guard let data = try? Data(contentsOf: file) else { return ["is missing"] }
    if data.count > previewMaxBytes { return ["is \(data.count / 1024) KB, over the 512 KB limit"] }
    return previewProblems(html: String(decoding: data, as: UTF8.self))
}

// MARK: History

/// The preview's versions on disk: `v1`, `v2`… under `root`, with `history.json` written atomically after every change.
public struct PreviewHistory: Codable, Equatable, Sendable {
    /// Version folder names, oldest first.
    public private(set) var versions: [String] = []
    public private(set) var current: String?
    public private(set) var saved: String?
    /// `<support>/first-run/preview`; not stored in the file.
    public private(set) var root: URL

    private enum CodingKeys: String, CodingKey { case versions, current, saved }

    public init(root: URL) { self.root = root }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        versions = try c.decode([String].self, forKey: .versions)
        current = try c.decodeIfPresent(String.self, forKey: .current)
        saved = try c.decodeIfPresent(String.self, forKey: .saved)
        root = URL(fileURLWithPath: "/")
    }

    /// `<support>/first-run/preview`.
    public static func folder(support: URL) -> URL {
        support.appendingPathComponent("first-run", isDirectory: true).appendingPathComponent("preview", isDirectory: true)
    }

    public var file: URL { root.appendingPathComponent("history.json") }

    public func folder(of version: String) -> URL { root.appendingPathComponent(version, isDirectory: true) }

    /// The current version's folder, if there is one.
    public var currentFolder: URL? { current.map(folder(of:)) }

    /// The current version's valid screens, in order.
    public var currentScreens: [PreviewScreen] { currentFolder.map { previewScreens(in: $0) } ?? [] }

    /// Reads the history in `root`, or an empty one when there is none yet. Versions whose folder is gone are dropped.
    public static func load(root: URL) throws -> PreviewHistory {
        let file = root.appendingPathComponent("history.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return PreviewHistory(root: root) }
        var history = try JSONDecoder().decode(PreviewHistory.self, from: Data(contentsOf: file))
        history.root = root
        var isDir: ObjCBool = false
        history.versions = history.versions.filter { name in
            isPreviewVersion(name) && FileManager.default.fileExists(atPath: history.folder(of: name).path, isDirectory: &isDir) && isDir.boolValue
        }
        if let current = history.current, !history.versions.contains(current) { history.current = history.versions.last }
        if let saved = history.saved, !history.versions.contains(saved) { history.saved = nil }
        return history
    }

    /// Makes a new version folder and makes it current. It starts as a copy of the current version, or empty for the first one.
    /// Versions after the current one (left by `undo`) are dropped, unless saved.
    @discardableResult
    public mutating func change() throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        if let current, let at = versions.firstIndex(of: current) {
            for name in versions[(at + 1)...] where name != saved {
                try? files.removeItem(at: folder(of: name))
                versions.removeAll { $0 == name }
            }
        }
        let next = "v\((versions.compactMap { Int($0.dropFirst()) }.max() ?? 0) + 1)"
        let target = folder(of: next)
        if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
        if let source = currentFolder, files.fileExists(atPath: source.path) {
            try files.copyItem(at: source, to: target)
        } else {
            try files.createDirectory(at: target, withIntermediateDirectories: true)
        }
        versions.append(next)
        current = next
        try write()
        previewLog("preview version \(next) created")
        return target
    }

    /// Goes back one version. Does nothing at the first one.
    public mutating func undo() throws {
        guard let current, let at = versions.firstIndex(of: current), at > 0 else { return }
        self.current = versions[at - 1]
        try write()
    }

    /// Marks the current version as the one to keep.
    public mutating func save() throws {
        saved = current
        try write()
    }

    /// Deletes every version and the history file.
    public mutating func restart() throws {
        let files = FileManager.default
        for name in versions { try? files.removeItem(at: folder(of: name)) }
        if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
        versions = []
        current = nil
        saved = nil
        previewLog("preview restarted")
    }

    private func write() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: file, options: .atomic)
    }
}

private func isPreviewVersion(_ name: String) -> Bool {
    name.hasPrefix("v") && Int(name.dropFirst()).map { $0 > 0 } == true
}

// MARK: Generation

/// Why a preview could not be made, in terms a person can act on.
public enum PreviewFailure: Equatable, Sendable {
    case noConnection
    case quota
    case timedOut
    case invalidResponse
}

public enum PreviewEvent: Equatable, Sendable {
    /// Screen `index` (1-based, in `telas.json` order) is written and passed the offline check.
    case screenReady(index: Int, title: String)
    case finished
    case failed(PreviewFailure)
    case cancelled
}

/// Time for the preview, injectable so tests can jump past the 10-minute limit.
public protocol PreviewClock: Sendable {
    func now() -> Date
    /// Waits until the next look at the folder.
    func sleep() async
}

public struct SystemPreviewClock: PreviewClock {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep() async { try? await Task.sleep(nanoseconds: 500_000_000) }
}

/// Maps a driver's error text to a cause a person understands.
public func previewFailure(for message: String) -> PreviewFailure {
    let text = message.lowercased()
    let connection = ["network", "connection", "offline", "enotfound", "econnrefused", "econnreset", "etimedout", "getaddrinfo", "dns", "internet", "unreachable"]
    let quota = ["quota", "rate limit", "rate_limit", "usage limit", "credit", "billing", "429", "overloaded"]
    if quota.contains(where: text.contains) { return .quota }
    if connection.contains(where: text.contains) { return .noConnection }
    return .invalidResponse
}

/// Runs one AI session that writes the preview screens into a version folder and reports each screen as it becomes valid.
public actor PreviewGeneration {
    /// The ceiling for one generation, in seconds.
    public static let limit: TimeInterval = 10 * 60

    public nonisolated let events: AsyncStream<PreviewEvent>
    private let continuation: AsyncStream<PreviewEvent>.Continuation

    private let driver: any AgentDriver
    private let folder: URL
    private let prompt: String
    private let model: String
    private let effort: Effort
    private let clock: any PreviewClock

    /// Bumped by every start, retry and cancel, so an older run's loop stops on its own.
    private var run = 0
    private var active = false
    /// Files already reported with `.screenReady`.
    private var reported = Set<String>()
    /// Size and date of each screen when the run started; a file only counts as new work once it changes.
    private var baseline: [String: FileStamp] = [:]
    private var outside: [String: FileStamp] = [:]
    private var turnEnded = false
    private var agentFailure: PreviewFailure?
    private var streamClosed = false
    private var fixSent = false
    private var startedAt = Date.distantPast

    public init(driver: any AgentDriver, folder: URL, prompt: String, model: String, effort: Effort, clock: any PreviewClock = SystemPreviewClock()) {
        self.driver = driver
        self.folder = folder
        self.prompt = prompt
        self.model = model
        self.effort = effort
        self.clock = clock
        (events, continuation) = AsyncStream<PreviewEvent>.makeStream()
    }

    /// Starts the first attempt. Returns once the AI was asked; progress arrives on `events`.
    public func start() async {
        await begin(prompt: prompt)
    }

    /// Starts again in the same folder after a failure or cancel. Screens already reported stay and are not reported again.
    public func retry() async {
        guard !active else { return }
        let ready = previewScreens(in: folder).map(\.file).filter(reported.contains)
        await begin(prompt: previewRetryPrompt(base: prompt, ready: ready))
    }

    /// Stops the AI and reports `.cancelled`.
    public func cancel() async {
        guard active else { return }
        run += 1
        active = false
        await driver.interrupt()
        log("cancelled")
        continuation.yield(.cancelled)
    }

    private func begin(prompt: String) async {
        guard !active else { return }
        run += 1
        let id = run
        active = true
        turnEnded = false
        agentFailure = nil
        streamClosed = false
        fixSent = false
        startedAt = clock.now()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            finish(.failed(.invalidResponse), id: id)
            return
        }
        baseline = stamps(in: folder)
        outside = stamps(in: folder.deletingLastPathComponent(), skipping: folder.lastPathComponent)
        log("generation started")
        let stream: AsyncStream<AgentEvent>
        do {
            // AgentAccess has only `.full` and `.readOnly`; writing screens needs `.full`. The prompt keeps the AI inside
            // `cwd`, and `check` refuses the run when anything next to the folder changed.
            stream = try await driver.start(prompt: prompt, cwd: folder, model: model, effort: effort, access: .full)
        } catch {
            finish(.failed(previewFailure(for: String(describing: error))), id: id)
            return
        }
        guard id == run else { return }
        Task { [weak self] in
            for await event in stream { await self?.note(event, id: id) }
            await self?.closed(id: id)
        }
        Task { [weak self] in await self?.watch(id: id) }
    }

    private func note(_ event: AgentEvent, id: Int) {
        guard id == run else { return }
        switch event {
        case .turnEnded(let isError, let text):
            if isError { agentFailure = previewFailure(for: text) } else { turnEnded = true }
        case .quota:
            agentFailure = .quota
        case .error(let text):
            agentFailure = previewFailure(for: text)
        default:
            break
        }
    }

    private func closed(id: Int) {
        guard id == run else { return }
        streamClosed = true
    }

    private func watch(id: Int) async {
        while id == run, active {
            report(final: false)
            if let failure = agentFailure {
                await driver.interrupt()
                finish(.failed(failure), id: id)
                return
            }
            if turnEnded {
                if await settle(id: id) { return }
            } else if streamClosed {
                finish(.failed(.invalidResponse), id: id)
                return
            }
            if clock.now().timeIntervalSince(startedAt) > Self.limit {
                await driver.interrupt()
                finish(.failed(.timedOut), id: id)
                return
            }
            await clock.sleep()
        }
    }

    /// The AI ended its turn. Asks once more for missing or refused screens; otherwise ends the run. Returns true when it ended.
    private func settle(id: Int) async -> Bool {
        let listed = previewManifest(in: folder) ?? []
        var problems: [String: [String]] = [:]
        for screen in listed {
            let found = previewFileProblems(folder.appendingPathComponent(screen.file))
            if !found.isEmpty { problems[screen.file] = found }
        }
        if listed.isEmpty { problems["telas.json"] = ["is missing or not a JSON list of {\"file\",\"title\"}"] }
        if !problems.isEmpty, !fixSent {
            fixSent = true
            turnEnded = false
            log("asking again for \(problems.keys.sorted().joined(separator: ", "))")
            do {
                try await driver.send(previewFixPrompt(problems: problems))
                return false
            } catch {
                log("could not ask again: \(error)")
            }
        }
        guard id == run else { return true }
        report(final: true)
        if stamps(in: folder.deletingLastPathComponent(), skipping: folder.lastPathComponent) != outside {
            log("files next to the version folder changed during generation")
            finish(.failed(.invalidResponse), id: id)
        } else if previewScreens(in: folder).count < previewMinScreens {
            finish(.failed(.invalidResponse), id: id)
        } else {
            finish(.finished, id: id)
        }
        return true
    }

    /// Reports valid screens in list order. While the AI works, it stops at the first screen not ready yet so the order holds;
    /// at the end, it reports every valid screen left and skips refused ones.
    private func report(final: Bool) {
        guard let listed = previewManifest(in: folder) else { return }
        for (offset, screen) in listed.enumerated() where !reported.contains(screen.file) {
            let file = folder.appendingPathComponent(screen.file)
            let fresh = final || baseline[screen.file] == nil || baseline[screen.file] != stamp(of: file)
            guard fresh, previewFileProblems(file).isEmpty else {
                if final { continue } else { return }
            }
            reported.insert(screen.file)
            log("screen \(offset + 1) ready")
            continuation.yield(.screenReady(index: offset + 1, title: screen.title))
        }
    }

    private func finish(_ event: PreviewEvent, id: Int) {
        guard id == run, active else { return }
        active = false
        switch event {
        case .finished: log("finished")
        case .failed(let failure): log("failed: \(failure)")
        default: break
        }
        continuation.yield(event)
    }

    /// Logs one step with the seconds spent since the run started, to measure the first run's 15 minutes (S1).
    private func log(_ step: String) {
        let seconds = Int(clock.now().timeIntervalSince(startedAt))
        previewLog("preview \(folder.lastPathComponent): \(step) after \(seconds)s")
    }
}

private struct FileStamp: Equatable {
    var size: Int
    var modified: Date?
}

private func stamp(of file: URL) -> FileStamp? {
    guard let a = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
    return FileStamp(size: (a[.size] as? NSNumber)?.intValue ?? 0, modified: a[.modificationDate] as? Date)
}

/// Every file under `folder` with its size and date, except the version folder `skipping` and `history.json`, which the app
/// itself may rewrite while the AI works.
private func stamps(in folder: URL, skipping: String? = nil) -> [String: FileStamp] {
    guard let walker = FileManager.default.enumerator(atPath: folder.path) else { return [:] }
    var found: [String: FileStamp] = [:]
    while let path = walker.nextObject() as? String {
        if let skipping, path == skipping || path.hasPrefix(skipping + "/") || path == "history.json" { continue }
        found[path] = stamp(of: folder.appendingPathComponent(path))
    }
    return found
}

// MARK: Log

/// Logs under the `first-run` category; a no-op where `os` is missing (Linux).
func previewLog(_ message: String) {
    #if canImport(os)
    previewLogger.info("\(message, privacy: .public)")
    #endif
}

#if canImport(os)
private let previewLogger = Logger(subsystem: "app.cherryflow.mac", category: "first-run")
#endif
