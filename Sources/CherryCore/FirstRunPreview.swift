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
private let screenName = try! NSRegularExpression(pattern: #"\Atela-0[1-6]\.html\z"#)

private func isScreenName(_ name: String) -> Bool {
    screenName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
}

/// The screens listed in `telas.json` in `folder`. Only the first 6 entries count; within them, entries not named
/// `tela-01.html` … `tela-06.html` are dropped, so a listed path can never point outside the folder. With `validOnly`, only
/// screens approved by `previewApproved` are kept: the file passes `previewProblems` and every screen it links to is
/// approved too.
public func previewScreens(in folder: URL, validOnly: Bool = true) -> [PreviewScreen] {
    let all = previewManifest(in: folder) ?? []
    guard validOnly else { return all }
    let approved = previewApproved(in: folder, listed: all, allowPending: false)
    return all.filter { approved[$0.file] != nil }
}

/// The listed screens that pass the offline check, each with the exact content that passed. A screen linking to a screen
/// that is not approved is not approved either, repeated until nothing changes. With `allowPending`, a link to a listed
/// screen not written yet still counts, so screens can be reported while the AI writes the rest.
func previewApproved(in folder: URL, listed: [PreviewScreen], allowPending: Bool) -> [String: Data] {
    let names = Set(listed.map(\.file))
    var approved: [String: Data] = [:]
    var links: [String: Set<String>] = [:]
    var missing = Set<String>()
    for screen in listed {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(screen.file)) else {
            missing.insert(screen.file)
            continue
        }
        guard data.count <= previewMaxBytes else { continue }
        let html = String(decoding: data, as: UTF8.self)
        let targets = previewLinkedFiles(html: html)
        guard previewProblems(html: html).isEmpty, targets.isSubset(of: names) else { continue }
        approved[screen.file] = data
        links[screen.file] = targets
    }
    var changed = true
    while changed {
        changed = false
        for (file, targets) in links where approved[file] != nil {
            if !targets.allSatisfy({ approved[$0] != nil || (allowPending && missing.contains($0)) }) {
                approved[file] = nil
                changed = true
            }
        }
    }
    return approved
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
        // Only a history file confirmed missing means "no history yet"; a folder that cannot be read throws.
        guard try previewPathExists(file) else { return PreviewHistory(root: root) }
        var history = try JSONDecoder().decode(PreviewHistory.self, from: Data(contentsOf: file))
        history.root = root
        let base = history
        history.versions = try history.versions.filter { try isPreviewVersion($0) && previewPathExists(base.folder(of: $0)) && isFolder(base.folder(of: $0)) }
        history.parents = history.parents.filter { history.versions.contains($0.key) && history.versions.contains($0.value) }
        if let current = history.current, !history.versions.contains(current) { history.current = history.versions.last }
        if let saved = history.saved, !history.versions.contains(saved) { history.saved = nil }
        return history
    }

    /// The name `change` gives the next version.
    public var nextVersion: String { "v\((versions.compactMap { Int($0.dropFirst()) }.max() ?? 0) + 1)" }

    /// Makes a new version folder and makes it current. It starts as a copy of the current version, or empty for the first one.
    /// Versions after the current one (left by `undo`) are dropped, unless saved. Nothing changes on disk or in the history
    /// until the copy and `history.json` are both written; old folders are only deleted after that.
    @discardableResult
    public mutating func change() throws -> URL {
        try change(removing: removeItem)
    }

    /// `change`, with the calls that copy the current version and delete dropped versions passed in so tests can make
    /// them fail.
    @discardableResult
    mutating func change(
        copying copy: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
        removing remove: (URL) throws -> Void
    ) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let next = nextVersion
        let target = folder(of: next)
        if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
        do {
            if let source = currentFolder, isFolder(source) {
                try copy(source, target)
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
        // A folder that cannot be deleted now stays on disk as an orphan; `restart` sweeps orphans too.
        for name in dropped { try? remove(folder(of: name)) }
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

    /// Deletes every version folder, the ones in the history and any `vN` folder left behind, and only then the history
    /// file and the state in memory. When a folder cannot be deleted, this throws `restartIncomplete` and leaves
    /// `history.json` and the state in memory as they were.
    public mutating func restart() throws {
        try restart(removing: removeItem)
    }

    /// `restart`, with the calls that check a path, list the root and delete folders passed in so tests can make them fail.
    /// Nothing in memory or on disk changes until every check has passed and every folder is gone.
    mutating func restart(
        exists: (URL) throws -> Bool = previewPathExists,
        listing list: (URL) throws -> [String] = { try FileManager.default.contentsOfDirectory(atPath: $0.path) },
        removing remove: (URL) throws -> Void
    ) throws {
        // Only a root confirmed missing holds nothing; a root that cannot be reached, or listed, stops the restart so no
        // version is left unseen.
        let entries = try exists(root) ? try list(root) : []
        let orphans = entries
            .filter { isPreviewVersion($0) && !versions.contains($0) && isFolder(folder(of: $0)) }
            .sorted { Int($0.dropFirst()) ?? 0 < Int($1.dropFirst()) ?? 0 }
        var left: [String] = []
        for name in versions + orphans {
            do {
                if try exists(folder(of: name)) { try remove(folder(of: name)) }
            } catch {
                left.append(name)
            }
        }
        guard left.isEmpty else {
            previewLog("preview restart left \(left.joined(separator: ", "))")
            throw PreviewHistoryError.restartIncomplete(left)
        }
        if try exists(file) { try FileManager.default.removeItem(at: file) }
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

private func removeItem(_ url: URL) throws { try FileManager.default.removeItem(at: url) }

/// True when `url` exists and false only when it is confirmed missing. Any other failure, such as a parent folder that
/// cannot be read, throws, so it is never taken for an empty history.
func previewPathExists(_ url: URL) throws -> Bool {
    do {
        _ = try FileManager.default.attributesOfItem(atPath: url.path)
        return true
    } catch let error as NSError {
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        let missing = (error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code))
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
        guard missing, underlying.map({ $0.domain != NSPOSIXErrorDomain || $0.code == Int(ENOENT) }) ?? true else { throw error }
        return false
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
/// Each attempt owns one driver session and closes it when the attempt ends, however it ends. Closing the session (ending
/// its event stream) is what makes every driver drop a turn still waiting to start, and it keeps a late event from one
/// attempt out of the next.
public actor PreviewGeneration {
    /// The ceiling for one generation, in seconds.
    public static let limit: TimeInterval = 10 * 60
    /// How many times an attempt tries to open its session while the driver may still be closing the previous one.
    static let openTries = 5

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

    /// Paths under the audited folder, outside the version folder, that changed during the last attempt; the AI was told
    /// never to touch them.
    public private(set) var outsideWrites: [String] = []

    /// Bumped by every start, retry and cancel, so an older attempt's tasks stop on their own.
    private var run = 0
    private var active = false
    /// The exact content of each screen when it was last reported (or when the generation began, for screens already there).
    private var reported: [String: Data] = [:]
    private var began = false
    private var openedBefore = false
    private var audit: [String: FileStamp] = [:]

    // The session of the current attempt. Events from any other session are ignored.
    private var session = 0
    private var opening: Task<Void, Never>?
    /// The fix-up `send()` still in flight, if any.
    private var sending: Task<Void, Never>?
    private var consumer: Task<Void, Never>?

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

    /// Starts again in the same folder after a failure or cancel, in a new session. Every valid screen on disk stays;
    /// screens already reported are not reported again unless the AI changes them. A new generation may retry too: that is
    /// how a preview left half done when the app quit goes on in its folder (S3), with the valid screens there counted as
    /// reported.
    public func retry() async {
        guard !active else { return }
        // Screens that pass the check, even when they link to a screen not written yet: the retry writes those.
        let listed = previewManifest(in: folder) ?? []
        let approved = previewApproved(in: folder, listed: listed, allowPending: true)
        let ready = listed.map(\.file).filter { approved[$0] != nil }
        await begin(prompt: previewRetryPrompt(base: prompt, ready: ready))
    }

    /// Stops the AI and reports `.cancelled`. A session still opening, or a turn still waiting to start, never runs.
    public func cancel() async {
        guard active else { return }
        // The cancelled mark comes first: from here no new `start()` or `send()` begins for this attempt.
        run += 1
        active = false
        // Interrupt, then wait for that call and for any `start()` or `send()` still in flight to return, so nothing the
        // driver does for this attempt can happen after `.cancelled`.
        await closeSession()
        checkOutside()
        log("cancelled")
        continuation.yield(.cancelled)
    }

    private func begin(prompt: String) async {
        guard !active else { return }
        // A cancelled or timed-out open may still be settling; wait so it cannot attach to this attempt.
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
            await finishAfterClosing(.failed(.invalidResponse), id: id)
            return
        }
        if !began {
            began = true
            // Screens copied from the previous version count as reported until the AI changes them.
            reported = previewApproved(in: folder, listed: previewManifest(in: folder) ?? [], allowPending: false)
        }
        audit = stamps(in: auditRoot, skipping: relativePath(of: folder, in: auditRoot))
        outsideWrites = []
        log("generation started")
        // The deadline runs from here: while the session opens and while a correction is sent.
        Task { [weak self] in await self?.watch(id: id) }
        open(prompt: prompt, id: id)
    }

    private func open(prompt: String, id: Int) {
        let (driver, folder, model, effort, clock) = (self.driver, self.folder, self.model, self.effort, self.clock)
        opening = Task { [weak self] in
            var tries = 0
            while true {
                do {
                    // AgentAccess has only `.full` and `.readOnly`; writing screens needs `.full`. The prompt keeps the AI
                    // inside `cwd`, and `checkOutside` refuses the attempt when anything else under `auditRoot` changed.
                    guard let self else { return }
                    let stream = try await self.racingDeadline(id: id) {
                        try await driver.start(prompt: prompt, cwd: folder, model: model, effort: effort, access: .full)
                    }
                    if let stream { await self.opened(stream, id: id) } else { await self.openLost(id: id) }
                    return
                } catch {
                    tries += 1
                    // The previous attempt's session may still be closing inside the driver; give it a moment.
                    guard tries < Self.openTries, !Task.isCancelled, await self?.mayTryOpenAgain(id: id) == true else {
                        await self?.openFailed(error, id: id)
                        return
                    }
                    await clock.sleep()
                }
            }
        }
    }

    private func mayTryOpenAgain(id: Int) -> Bool { openedBefore && id == run && active }

    /// True while attempt `id` may still call the driver: not cancelled, not ended, and within the limit.
    private func attemptAlive(id: Int) -> Bool {
        id == run && active && clock.now().timeIntervalSince(startedAt) <= Self.limit
    }

    /// Runs a driver call against the deadline and the cancel mark, in a task group. Returns nil when the attempt stopped
    /// first; the group still waits for the call to return, and a stream it opens late is ended so its turn never runs.
    private nonisolated func racingDeadline<T: Sendable>(id: Int, _ call: @escaping @Sendable () async throws -> T) async throws -> T? {
        let clock = self.clock
        return try await withThrowingTaskGroup(of: PreviewRaceOutcome<T>.self) { group in
            group.addTask { [weak self] in
                // No new call once the attempt is cancelled or past its limit.
                guard await self?.attemptAlive(id: id) == true else { return .stopped }
                return .done(try await call())
            }
            group.addTask { [weak self] in
                while !Task.isCancelled, await self?.attemptAlive(id: id) == true { await clock.sleep() }
                return .stopped
            }
            let first = try await group.next() ?? .stopped
            group.cancelAll()
            while let late = try? await group.next() {
                if case .done(let value) = late, case .stopped = first { await endLate(value) }
            }
            if case .done(let value) = first { return value }
            return nil
        }
    }

    private func openLost(id: Int) {
        opening = nil
        openedBefore = true
    }

    private func openFailed(_ error: any Error, id: Int) async {
        opening = nil
        await finishAfterClosing(.failed(previewFailure(for: String(describing: error))), id: id)
    }

    private func opened(_ stream: AsyncStream<AgentEvent>, id: Int) async {
        opening = nil
        openedBefore = true
        guard id == run, active else {
            // Cancelled or timed out while the session opened: end the stream so its turn never runs.
            await endLate(stream)
            return
        }
        session += 1
        let token = session
        consumer = Task { [weak self] in
            for await event in stream { await self?.note(event, session: token) }
            await self?.sessionClosed(token)
        }
    }

    /// Ends the current session: stops a session still opening, interrupts the turn and ends the event stream, which makes
    /// the driver close the session and drop any prompt still waiting for its turn.
    private func closeSession() async {
        opening?.cancel()
        sending?.cancel()
        session += 1
        await driver.interrupt()
        // Wait for a `start()` or `send()` still in flight to return before the attempt reports its end.
        if let opening { await opening.value }
        if let sending { await sending.value }
        opening = nil
        sending = nil
        // End the event stream and wait until it has ended: the driver's termination handler has then run, which is the
        // driver's signal to close the session and drop a turn still waiting to start.
        if let consumer {
            consumer.cancel()
            await consumer.value
        }
        consumer = nil
    }

    private func note(_ event: AgentEvent, session token: Int) {
        guard token == session, active else { return }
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

    private func sessionClosed(_ token: Int) {
        guard token == session else { return }
        consumer = nil
        if active { streamClosed = true }
    }

    private func watch(id: Int) async {
        while id == run, active {
            // The deadline wins over a turn that ends after it.
            if clock.now().timeIntervalSince(startedAt) > Self.limit {
                await finishAfterClosing(.failed(.timedOut), id: id)
                return
            }
            report(final: false)
            if let failure = agentFailure {
                await finishAfterClosing(.failed(failure), id: id)
                return
            }
            if turnEnded {
                if await settle(id: id) { return }
            } else if streamClosed {
                await finishAfterClosing(.failed(.invalidResponse), id: id)
                return
            }
            await clock.sleep()
        }
    }

    /// The AI ended its turn. Asks once more for missing or refused screens; otherwise ends the attempt. Returns true when
    /// it ended.
    private func settle(id: Int) async -> Bool {
        let listed = previewManifest(in: folder) ?? []
        let names = Set(listed.map(\.file))
        let approved = previewApproved(in: folder, listed: listed, allowPending: false)
        var problems: [String: [String]] = [:]
        for screen in listed where approved[screen.file] == nil {
            let found = previewFileProblems(folder.appendingPathComponent(screen.file), listed: names)
            problems[screen.file] = found.isEmpty ? ["links to a screen that is missing or refused"] : found
        }
        if listed.isEmpty { problems[previewManifestName] = ["is missing or not a JSON list of {\"file\",\"title\"}"] }
        if !problems.isEmpty, !fixSent {
            fixSent = true
            turnEnded = false
            log("asking again for \(problems.keys.sorted().joined(separator: ", "))")
            let text = previewFixPrompt(problems: problems, language: language)
            // Sent apart from the watch loop, so the deadline still holds while the driver starts the turn.
            sending = Task { [weak self] in await self?.sendFix(text, id: id) }
            return false
        }
        report(final: true)
        if previewScreens(in: folder).count < previewMinScreens {
            await finishAfterClosing(.failed(.invalidResponse), id: id)
        } else {
            keepOnlyValidScreens()
            await finishAfterClosing(.finished, id: id)
        }
        return true
    }

    private func sendFix(_ text: String, id: Int) async {
        guard attemptAlive(id: id) else { return }
        let driver = self.driver
        do {
            // Raced against the deadline and the cancel mark, like `start()`; the watch loop reports a timeout.
            _ = try await racingDeadline(id: id) { try await driver.send(text) }
        } catch {
            log("could not ask again: \(error)")
            if id == run, active { turnEnded = true }
        }
    }

    /// Reports approved screens in list order, using the same content that passed the check to tell whether a screen is
    /// new or changed. While the AI works, it stops at the first listed screen that is not ready and was never reported,
    /// so the order holds; at the end it reports every approved screen left and skips refused ones.
    private func report(final: Bool) {
        guard let listed = previewManifest(in: folder) else { return }
        let approved = previewApproved(in: folder, listed: listed, allowPending: !final)
        for (offset, screen) in listed.enumerated() {
            guard let data = approved[screen.file] else {
                if final || reported[screen.file] != nil { continue } else { return }
            }
            if reported[screen.file] == data { continue }
            reported[screen.file] = data
            log("screen \(offset + 1) ready")
            continuation.yield(.screenReady(index: offset + 1, title: screen.title))
        }
    }

    /// Leaves only `telas.json` and the approved screens, so a valid screen can never open a refused file.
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

    /// Ends the attempt and its session. Writes outside the version folder turn any ending but a cancel into a failure.
    private func finishAfterClosing(_ event: PreviewEvent, id: Int) async {
        guard id == run, active else { return }
        active = false
        // Past the limit, an attempt can only time out, never finish.
        var event = event
        if event == .finished, clock.now().timeIntervalSince(startedAt) > Self.limit { event = .failed(.timedOut) }
        await closeSession()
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

private enum PreviewRaceOutcome<T: Sendable>: Sendable {
    case done(T)
    case stopped
}

/// Ends a session stream the attempt no longer wants, so the driver closes it and drops a turn still waiting to start.
/// Returns once the stream has ended and the driver's termination handler has run.
private func endLate<T>(_ value: T) async {
    guard let stream = value as? AsyncStream<AgentEvent> else { return }
    let ending = Task { for await _ in stream {} }
    ending.cancel()
    await ending.value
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
