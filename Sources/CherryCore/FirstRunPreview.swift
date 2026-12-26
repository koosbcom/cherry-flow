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

private let previewManifestName = "telas.json"
private let screenName = try! NSRegularExpression(pattern: #"^tela-0[1-6]\.html$"#)

private func isScreenName(_ name: String) -> Bool {
    screenName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
}

/// The screens listed in `telas.json` in `folder`. Only the first 6 entries count; within them, entries not named
/// `tela-01.html` … `tela-06.html` are dropped, so a listed path can never point outside the folder. With `validOnly`, only
/// screens whose file exists, passes `previewProblems` and links only to listed screens are kept.
public func previewScreens(in folder: URL, validOnly: Bool = true) -> [PreviewScreen] {
    let all = previewManifest(in: folder) ?? []
    guard validOnly else { return all }
    let listed = Set(all.map(\.file))
    return all.filter { previewFileProblems(folder.appendingPathComponent($0.file), listed: listed).isEmpty }
}

func previewManifest(in folder: URL) -> [PreviewScreen]? {
    guard let data = try? Data(contentsOf: folder.appendingPathComponent(previewManifestName)),
          let entries = try? JSONDecoder().decode([PreviewScreen].self, from: data) else { return nil }
    if entries.count > previewMaxScreens {
        previewLog("telas.json lists \(entries.count) screens; keeping the first \(previewMaxScreens)")
    }
    var seen = Set<String>()
    return entries.prefix(previewMaxScreens).filter { isScreenName($0.file) && seen.insert($0.file).inserted }
}

// MARK: Offline check

private let previewRefusals: [(NSRegularExpression, String)] = [
    (#"\b(?:src|href|action|poster|data|formaction)\s*=\s*["']?\s*(?:https?:)?//"#, "links to an external address in src or href"),
    (#"\bsrcset\s*=\s*(?:"[^"]*|'[^']*|[^\s>]*)(?:https?:)?//"#, "links to an external address in srcset"),
    (#"url\(\s*["']?\s*(?:https?:)?//"#, "loads a CSS url() from an external address"),
    (#"@import\b"#, "imports CSS with @import"),
    (#"<script\b[^>]*\bsrc\s*="#, "loads a script file with <script src>"),
    (#"\bfetch\s*\("#, "calls fetch("),
    (#"\bXMLHttpRequest\b"#, "uses XMLHttpRequest"),
    (#"\bWebSocket\b"#, "uses WebSocket"),
    (#"<iframe\b"#, "embeds an <iframe>"),
].map { (try! NSRegularExpression(pattern: $0.0, options: [.caseInsensitive]), $0.1) }

private let pageTag = try! NSRegularExpression(pattern: #"<(?:html|body)\b"#, options: [.caseInsensitive])
private let linkTarget = try! NSRegularExpression(pattern: #"\b(?:src|href)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, options: [.caseInsensitive])

/// Why a screen may not be shown offline; empty when it is a self-contained page whose links stay on screens.
public func previewProblems(html: String) -> [String] {
    var problems: [String] = []
    let size = html.utf8.count
    if size > previewMaxBytes { problems.append("is \(size / 1024) KB, over the 512 KB limit") }
    let range = NSRange(html.startIndex..., in: html)
    if html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pageTag.firstMatch(in: html, range: range) == nil {
        problems.append("is empty or not an HTML page")
    }
    for (pattern, reason) in previewRefusals where pattern.firstMatch(in: html, range: range) != nil {
        problems.append(reason)
    }
    let local = previewLinkedFiles(html: html).filter { !isScreenName($0) }
    if !local.isEmpty { problems.append("links to files that are not screens: \(local.sorted().joined(separator: ", "))") }
    return problems
}

/// The local files a page points to with `src` or `href`, without fragments or queries. Anchors, `data:`, `mailto:`, `tel:`
/// and `javascript:` targets are not files; external addresses are left to `previewProblems`.
func previewLinkedFiles(html: String) -> Set<String> {
    var files = Set<String>()
    for match in linkTarget.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
        let value = (1...3).lazy.compactMap { Range(match.range(at: $0), in: html).map { String(html[$0]) } }.first ?? ""
        var target = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cut = target.firstIndex(where: { $0 == "#" || $0 == "?" }) { target = String(target[..<cut]) }
        let lower = target.lowercased()
        if target.isEmpty || lower.hasPrefix("//") || ["data:", "mailto:", "tel:", "javascript:", "http:", "https:"].contains(where: lower.hasPrefix) { continue }
        files.insert(target.hasPrefix("./") ? String(target.dropFirst(2)) : target)
    }
    return files
}

/// `previewProblems` for a file on disk; with `listed`, links to screens missing from `telas.json` are refused too.
func previewFileProblems(_ file: URL, listed: Set<String>? = nil) -> [String] {
    guard let data = try? Data(contentsOf: file) else { return ["is missing"] }
    if data.count > previewMaxBytes { return ["is \(data.count / 1024) KB, over the 512 KB limit"] }
    let html = String(decoding: data, as: UTF8.self)
    var problems = previewProblems(html: html)
    if let listed {
        let unlisted = previewLinkedFiles(html: html).filter { isScreenName($0) && !listed.contains($0) }
        if !unlisted.isEmpty { problems.append("links to screens not in telas.json: \(unlisted.sorted().joined(separator: ", "))") }
    }
    return problems
}

// MARK: History

public enum PreviewHistoryError: Error, Equatable {
    /// `restart` could not delete these versions; they stay in the history.
    case restartIncomplete([String])
}

/// The preview's versions on disk: `v1`, `v2`… under `root`, with `history.json` written atomically after every change.
public struct PreviewHistory: Codable, Equatable, Sendable {
    /// Version folder names, oldest first.
    public private(set) var versions: [String] = []
    public private(set) var current: String?
    public private(set) var saved: String?
    /// The version each one was copied from, so `undo` goes back to where a change started.
    public private(set) var parents: [String: String] = [:]
    /// `<support>/first-run/preview`; not stored in the file.
    public private(set) var root: URL

    private enum CodingKeys: String, CodingKey { case versions, current, saved, parents }

    public init(root: URL) { self.root = root }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        versions = try c.decode([String].self, forKey: .versions)
        current = try c.decodeIfPresent(String.self, forKey: .current)
        saved = try c.decodeIfPresent(String.self, forKey: .saved)
        parents = try c.decodeIfPresent([String: String].self, forKey: .parents) ?? [:]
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
        history.versions = history.versions.filter { isPreviewVersion($0) && isFolder(history.folder(of: $0)) }
        history.parents = history.parents.filter { history.versions.contains($0.key) && history.versions.contains($0.value) }
        if let current = history.current, !history.versions.contains(current) { history.current = history.versions.last }
        if let saved = history.saved, !history.versions.contains(saved) { history.saved = nil }
        return history
    }

    /// Makes a new version folder and makes it current. It starts as a copy of the current version, or empty for the first one.
    /// Versions after the current one (left by `undo`) are dropped, unless saved. Nothing changes on disk or in the history
    /// until the copy and `history.json` are both written; old folders are only deleted after that.
    @discardableResult
    public mutating func change() throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let next = "v\((versions.compactMap { Int($0.dropFirst()) }.max() ?? 0) + 1)"
        let target = folder(of: next)
        if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
        do {
            if let source = currentFolder, isFolder(source) {
                try files.copyItem(at: source, to: target)
            } else {
                try files.createDirectory(at: target, withIntermediateDirectories: true)
            }
        } catch {
            try? files.removeItem(at: target)
            throw error
        }

        var updated = self
        var dropped: [String] = []
        if let current, let at = versions.firstIndex(of: current) {
            dropped = versions[(at + 1)...].filter { $0 != saved }
        }
        updated.versions.removeAll { dropped.contains($0) }
        for name in dropped { updated.parents[name] = nil }
        updated.versions.append(next)
        updated.parents[next] = current
        updated.current = next
        do {
            try updated.write()
        } catch {
            try? files.removeItem(at: target)
            throw error
        }
        self = updated
        for name in dropped { try? files.removeItem(at: folder(of: name)) }
        previewLog("preview version \(next) created")
        return target
    }

    /// Goes back one step: to the version the current one was copied from, or the one before it. Does nothing at the first.
    public mutating func undo() throws {
        guard let current, let at = versions.firstIndex(of: current) else { return }
        let back = parents[current].flatMap { versions.contains($0) ? $0 : nil } ?? (at > 0 ? versions[at - 1] : nil)
        guard let back else { return }
        var updated = self
        updated.current = back
        try updated.write()
        self = updated
    }

    /// Marks the current version as the one to keep.
    public mutating func save() throws {
        var updated = self
        updated.saved = current
        try updated.write()
        self = updated
    }

    /// Deletes every version and then the history file. When a folder cannot be deleted, the history keeps the versions
    /// still on disk and this throws `restartIncomplete`.
    public mutating func restart() throws {
        let files = FileManager.default
        var left: [String] = []
        for name in versions where files.fileExists(atPath: folder(of: name).path) {
            do { try files.removeItem(at: folder(of: name)) } catch { left.append(name) }
        }
        guard left.isEmpty else {
            var updated = self
            updated.versions = versions.filter(left.contains)
            updated.parents = parents.filter { left.contains($0.key) && left.contains($0.value) }
            if let current, !left.contains(current) { updated.current = left.last }
            if let saved, !left.contains(saved) { updated.saved = nil }
            try? updated.write()
            self = updated
            previewLog("preview restart left \(left.joined(separator: ", "))")
            throw PreviewHistoryError.restartIncomplete(left)
        }
        if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
        versions = []
        current = nil
        saved = nil
        parents = [:]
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

private func isFolder(_ url: URL) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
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
    /// Screen `index` (1-based, in `telas.json` order) is written and passed the offline check. A screen the AI changes again
    /// is reported again.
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

/// Runs the AI that writes the preview screens into a version folder and reports each screen as it becomes valid.
/// One driver session serves every attempt: a retry sends its prompt into the open session, because the drivers refuse a
/// second `start` while one is open.
public actor PreviewGeneration {
    /// The ceiling for one generation, in seconds.
    public static let limit: TimeInterval = 10 * 60

    public nonisolated let events: AsyncStream<PreviewEvent>
    private let continuation: AsyncStream<PreviewEvent>.Continuation

    private let driver: any AgentDriver
    private let folder: URL
    private let auditRoot: URL
    private let prompt: String
    private let model: String
    private let effort: Effort
    private let language: String
    private let clock: any PreviewClock

    /// Paths outside the version folder that changed during the last attempt; the AI was told never to touch them.
    public private(set) var outsideWrites: [String] = []

    /// Bumped by every start, retry and cancel, so an older attempt's tasks stop on their own.
    private var run = 0
    private var active = false
    /// The stamp of each screen when it was last reported (or when the generation began, for screens already there).
    private var reported: [String: FileStamp] = [:]
    private var began = false
    private var audit: [String: FileStamp] = [:]

    // The driver session, shared by every attempt.
    private var opening: Task<Void, Never>?
    private var openingStart: Task<AsyncStream<AgentEvent>, Error>?
    private var consumer: Task<Void, Never>?
    private var sessionOpen = false
    private var turnActive = false

    // One attempt.
    private var turnEnded = false
    private var agentFailure: PreviewFailure?
    private var streamClosed = false
    private var fixSent = false
    private var startedAt = Date.distantPast

    /// `auditRoot` is the folder watched for writes outside `folder`. By default it is `<support>/first-run` when `folder`
    /// is `<support>/first-run/preview/vN`, which covers `history.json`, every other version and the level above `preview`;
    /// otherwise the folder holding `folder`.
    public init(driver: any AgentDriver, folder: URL, prompt: String, model: String, effort: Effort, language: String = "pt-BR",
                clock: any PreviewClock = SystemPreviewClock(), auditRoot: URL? = nil) {
        self.driver = driver
        self.folder = folder.standardizedFileURL
        let parent = folder.deletingLastPathComponent()
        let byDefault = parent.lastPathComponent == "preview" ? parent.deletingLastPathComponent() : parent
        self.auditRoot = (auditRoot ?? byDefault).standardizedFileURL
        self.prompt = prompt
        self.model = model
        self.effort = effort
        self.language = language
        self.clock = clock
        (events, continuation) = AsyncStream<PreviewEvent>.makeStream()
    }

    /// Starts the first attempt. Returns once the attempt is under way; progress arrives on `events`.
    public func start() async {
        await begin(prompt: prompt)
    }

    /// Starts again in the same folder after a failure or cancel. Every valid screen on disk stays; screens already
    /// reported are not reported again unless the AI changes them.
    public func retry() async {
        guard !active, began else { return }
        let ready = previewScreens(in: folder).map(\.file)
        await begin(prompt: previewRetryPrompt(base: prompt, ready: ready))
    }

    /// Stops the AI and reports `.cancelled`. A session still opening is stopped before its turn can start.
    public func cancel() async {
        guard active else { return }
        run += 1
        active = false
        openingStart?.cancel()
        await driver.interrupt()
        checkOutside()
        log("cancelled")
        continuation.yield(.cancelled)
    }

    private func begin(prompt: String) async {
        guard !active else { return }
        // A cancelled or timed-out open may still be settling; wait so the session state is known.
        if let opening { await opening.value }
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
        if !began {
            began = true
            // Screens copied from the previous version count as reported until the AI changes them.
            let listed = Set((previewManifest(in: folder) ?? []).map(\.file))
            for screen in previewScreens(in: folder) {
                if let stamp = stamp(of: folder.appendingPathComponent(screen.file)), listed.contains(screen.file) { reported[screen.file] = stamp }
            }
        }
        audit = stamps(in: auditRoot, skipping: relativePath(of: folder, in: auditRoot))
        outsideWrites = []
        log("generation started")
        // The deadline runs from here, while the session opens and while a correction is sent.
        Task { [weak self] in await self?.watch(id: id) }
        if sessionOpen {
            Task { [weak self] in await self?.sendIntoSession(prompt, id: id) }
        } else {
            open(prompt: prompt, id: id)
        }
    }

    private func open(prompt: String, id: Int) {
        let (driver, folder, model, effort) = (self.driver, self.folder, self.model, self.effort)
        // AgentAccess has only `.full` and `.readOnly`; writing screens needs `.full`. The prompt keeps the AI inside
        // `cwd`, and `checkOutside` refuses the attempt when anything else under `auditRoot` changed.
        let starting = Task { try await driver.start(prompt: prompt, cwd: folder, model: model, effort: effort, access: .full) }
        openingStart = starting
        opening = Task { [weak self] in
            let result = await starting.result
            await self?.opened(result, id: id)
        }
    }

    private func opened(_ result: Result<AsyncStream<AgentEvent>, Error>, id: Int) async {
        opening = nil
        openingStart = nil
        switch result {
        case .failure(let error):
            if id == run { finish(.failed(previewFailure(for: String(describing: error))), id: id) }
        case .success(let stream):
            sessionOpen = true
            turnActive = true
            consumer = Task { [weak self] in
                for await event in stream { await self?.note(event) }
                await self?.sessionClosed()
            }
            // Cancelled or timed out while the session opened: stop the turn it just started.
            if id != run || !active { await driver.interrupt() }
        }
    }

    private func sendIntoSession(_ text: String, id: Int) async {
        while turnActive, sessionOpen, id == run, active { await clock.sleep() }
        guard id == run, active else { return }
        guard sessionOpen else {
            open(prompt: text, id: id)
            return
        }
        turnActive = true
        do {
            try await driver.send(text)
        } catch {
            turnActive = false
            // The session no longer takes turns: drop it so the next attempt opens a new one.
            consumer?.cancel()
            consumer = nil
            sessionOpen = false
            if id == run { finish(.failed(previewFailure(for: String(describing: error))), id: id) }
        }
    }

    private func note(_ event: AgentEvent) {
        switch event {
        case .turnEnded(let isError, let text):
            turnActive = false
            guard active else { return }
            if isError { agentFailure = previewFailure(for: text) } else { turnEnded = true }
        case .quota:
            if active { agentFailure = .quota }
        case .error(let text):
            turnActive = false
            if active { agentFailure = previewFailure(for: text) }
        default:
            break
        }
    }

    private func sessionClosed() {
        sessionOpen = false
        turnActive = false
        consumer = nil
        if active { streamClosed = true }
    }

    private func watch(id: Int) async {
        while id == run, active {
            // The deadline wins over a turn that ends after it.
            if clock.now().timeIntervalSince(startedAt) > Self.limit {
                openingStart?.cancel()
                await driver.interrupt()
                finish(.failed(.timedOut), id: id)
                return
            }
            report(final: false)
            if let failure = agentFailure {
                await driver.interrupt()
                finish(.failed(failure), id: id)
                return
            }
            if turnEnded {
                if settle(id: id) { return }
            } else if streamClosed {
                finish(.failed(.invalidResponse), id: id)
                return
            }
            await clock.sleep()
        }
    }

    /// The AI ended its turn. Asks once more for missing or refused screens; otherwise ends the attempt. Returns true when
    /// it ended.
    private func settle(id: Int) -> Bool {
        let listed = previewManifest(in: folder) ?? []
        let names = Set(listed.map(\.file))
        var problems: [String: [String]] = [:]
        for screen in listed {
            let found = previewFileProblems(folder.appendingPathComponent(screen.file), listed: names)
            if !found.isEmpty { problems[screen.file] = found }
        }
        if listed.isEmpty { problems[previewManifestName] = ["is missing or not a JSON list of {\"file\",\"title\"}"] }
        if !problems.isEmpty, !fixSent {
            fixSent = true
            turnEnded = false
            log("asking again for \(problems.keys.sorted().joined(separator: ", "))")
            let text = previewFixPrompt(problems: problems, language: language)
            // Sent apart from the watch loop, so the deadline still holds while the driver starts the turn.
            Task { [weak self] in await self?.sendFix(text, id: id) }
            return false
        }
        report(final: true)
        if previewScreens(in: folder).count < previewMinScreens {
            finish(.failed(.invalidResponse), id: id)
        } else {
            keepOnlyValidScreens()
            finish(.finished, id: id)
        }
        return true
    }

    private func sendFix(_ text: String, id: Int) async {
        guard id == run, active else { return }
        turnActive = true
        do {
            try await driver.send(text)
        } catch {
            turnActive = false
            log("could not ask again: \(error)")
            if id == run, active { turnEnded = true }
        }
    }

    /// Reports valid screens in list order. While the AI works, it stops at the first listed screen that is not ready yet so
    /// the order holds; screens already reported and unchanged never hold it up. At the end it reports every valid screen
    /// left and skips refused ones.
    private func report(final: Bool) {
        guard let listed = previewManifest(in: folder) else { return }
        let names = Set(listed.map(\.file))
        for (offset, screen) in listed.enumerated() {
            let file = folder.appendingPathComponent(screen.file)
            let now = stamp(of: file)
            if let now, reported[screen.file] == now { continue }
            guard now != nil, previewFileProblems(file, listed: names).isEmpty else {
                if final { continue } else { return }
            }
            reported[screen.file] = now
            log("screen \(offset + 1) ready")
            continuation.yield(.screenReady(index: offset + 1, title: screen.title))
        }
    }

    /// Leaves only `telas.json` and the screens that passed the check, so a valid screen can never open a refused file.
    private func keepOnlyValidScreens() {
        let valid = previewScreens(in: folder)
        let keep = Set(valid.map(\.file) + [previewManifestName])
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where !keep.contains(name) {
            log("removing \(name), which is not a valid screen")
            try? files.removeItem(at: folder.appendingPathComponent(name))
        }
        if valid != previewManifest(in: folder), let data = try? JSONEncoder().encode(valid) {
            try? data.write(to: folder.appendingPathComponent(previewManifestName), options: .atomic)
        }
    }

    /// Records anything under `auditRoot` but outside the version folder that changed since the attempt began.
    @discardableResult
    private func checkOutside() -> Bool {
        let now = stamps(in: auditRoot, skipping: relativePath(of: folder, in: auditRoot))
        let changed = Set(now.keys).union(audit.keys).filter { now[$0] != audit[$0] }.sorted()
        guard !changed.isEmpty else { return false }
        outsideWrites = changed
        log("files outside the version folder changed: \(changed.joined(separator: ", "))")
        return true
    }

    private func finish(_ event: PreviewEvent, id: Int) {
        guard id == run, active else { return }
        active = false
        var event = event
        if checkOutside() { event = .failed(.invalidResponse) }
        switch event {
        case .finished: log("finished")
        case .failed(let failure): log("failed: \(failure)")
        default: break
        }
        continuation.yield(event)
    }

    /// Logs one step with the seconds spent since the attempt started, to measure the first run's 15 minutes (S1).
    private func log(_ step: String) {
        let seconds = Int(clock.now().timeIntervalSince(startedAt))
        previewLog("preview \(folder.lastPathComponent): \(step) after \(seconds)s")
    }
}

private struct FileStamp: Equatable, Sendable {
    var size: Int
    var modified: Date?
}

private func stamp(of file: URL) -> FileStamp? {
    guard let a = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
    return FileStamp(size: (a[.size] as? NSNumber)?.intValue ?? 0, modified: a[.modificationDate] as? Date)
}

private func relativePath(of folder: URL, in root: URL) -> String? {
    let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
    return folder.path.hasPrefix(base) ? String(folder.path.dropFirst(base.count)) : nil
}

/// Every file and folder under `folder` with its size and date, except the subfolder at relative path `skipping`.
private func stamps(in folder: URL, skipping: String? = nil) -> [String: FileStamp] {
    guard let walker = FileManager.default.enumerator(atPath: folder.path) else { return [:] }
    var found: [String: FileStamp] = [:]
    while let path = walker.nextObject() as? String {
        if let skipping, path == skipping || path.hasPrefix(skipping + "/") {
            if path == skipping { walker.skipDescendants() }
            continue
        }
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
