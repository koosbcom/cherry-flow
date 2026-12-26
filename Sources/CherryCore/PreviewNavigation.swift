import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// CF-602: the rules behind the clickable preview screen. What the preview may open (only its own version folder, never the
// web), where the preview step picks up when the app opens again (S2, S3), and the words the AI gets for the answers.

// MARK: Navigation

/// True when the preview may open `url`: `about:blank`, or a `file` URL whose real path, with `..` and symbolic links
/// resolved, is an existing item inside `versionFolder`. Every other scheme (`http`, `https`, `data`, `javascript`…) is refused.
public func previewNavigationAllowed(_ url: URL, versionFolder: URL) -> Bool {
    if url.absoluteString == "about:blank" { return true }
    guard url.scheme?.lowercased() == "file", url.host.map({ $0.isEmpty || $0 == "localhost" }) ?? true,
          let folder = realPath(versionFolder.path), let target = realPath(url.path) else { return false }
    return target.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
}

/// WebKit content rules that keep a preview offline: every load is blocked, then loads from the version's own files (and
/// inline `about:`, `data:` and `blob:` content) are let through. Navigation is still decided only by
/// `previewNavigationAllowed`; these rules stop images, scripts, fetches and sockets from reaching the network. WebKit's
/// url-filter takes no `|` alternation, so each scheme has its own rule.
public let previewOfflineRules = """
[
  {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
  {"trigger": {"url-filter": "^file:"}, "action": {"type": "ignore-previous-rules"}},
  {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}},
  {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
  {"trigger": {"url-filter": "^blob:"}, "action": {"type": "ignore-previous-rules"}}
]
"""

/// The canonical path of an existing item, or nil when it does not exist.
private func realPath(_ path: String) -> String? {
    guard !path.isEmpty, let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

// MARK: Resume

/// What the preview step does when it opens.
public enum PreviewResume: Equatable, Sendable {
    /// Nothing generated yet: make the first version.
    case startGeneration
    /// A generation was left half done in `version`: retry it there, keeping `readyScreens`.
    case retryGeneration(version: String, readyScreens: [PreviewScreen])
    /// Show `version`, the current one, as it was.
    case showPreview(version: String)
}

/// Where the preview step picks up (S2, S3). With no current version it starts; in `.generating` it retries the current
/// version with the screens already valid there; in `.preview` it shows the current version.
public func previewResume(state: FirstRunState?, history: PreviewHistory?) -> PreviewResume {
    guard let state, let history, let current = history.current else { return .startGeneration }
    switch state.step {
    case .preview: return .showPreview(version: current)
    case .generating: return .retryGeneration(version: current, readyScreens: previewReadyScreens(in: history.folder(of: current)))
    case .idea, .kind, .look, .ai: return .startGeneration
    }
}

/// The screens ready so far while the AI still writes: the rule the engine reports them by, so a screen linking to a listed
/// screen not written yet counts. The clickable preview keeps the final rule, `previewScreens(in:)`.
public func previewReadyScreens(in folder: URL) -> [PreviewScreen] {
    let listed = previewManifest(in: folder) ?? []
    let approved = previewApproved(in: folder, listed: listed, allowPending: true)
    return listed.filter { approved[$0.file] != nil }
}

/// The screen the clickable preview opens first: the first one that passes the final check, or nil when none does.
public func previewEntryScreen(in folder: URL) -> PreviewScreen? {
    previewScreens(in: folder).first
}

// MARK: Attempts

/// Runs one `PreviewGeneration` for the preview screen. One listener reads its events for its whole life, so every retry
/// reports on the same stream. An attempt waits for `after` (the previous run stopping) before it begins, and a cancel stops
/// it whether it is still waiting, beginning or under way.
@MainActor public final class PreviewRun {
    public let generation: PreviewGeneration
    /// An attempt was asked for and has not ended (finished, failed or cancelled).
    public private(set) var running = false

    private let after: Task<Void, Never>?
    private let onEvent: @MainActor (PreviewEvent) -> Void
    private var listener: Task<Void, Never>?
    private var attempt: Task<Void, Never>?
    /// The cancel in flight, if any. `stop()` and the next attempt wait for it, so nothing new starts while the driver is
    /// still interrupting.
    private var cancelling: Task<Void, Never>?
    /// The attempt reached the generation: from here only the generation itself reports `.cancelled`.
    private var begun = false
    private var cancelRequested = false
    private var stopped = false

    public init(generation: PreviewGeneration, after: Task<Void, Never>?, onEvent: @escaping @MainActor (PreviewEvent) -> Void) {
        self.generation = generation
        self.after = after
        self.onEvent = onEvent
        listener = Task { [weak self] in
            for await event in generation.events {
                guard let self, !self.stopped else { return }
                self.receive(event)
            }
        }
    }

    /// The first attempt.
    public func start() { begin { await $0.start() } }

    /// Goes on in the same folder after a failure or a cancel, keeping the screens made.
    public func retry() { begin { await $0.retry() } }

    /// Stops the attempt. One still waiting to begin never begins and reports `.cancelled` here.
    public func cancel() {
        guard running, !cancelRequested, !stopped else { return }
        cancelRequested = true
        if begun {
            let (generation, previous) = (self.generation, cancelling)
            cancelling = Task {
                await previous?.value
                await generation.cancel()
            }
        } else {
            attempt?.cancel()
            running = false
            onEvent(.cancelled)
        }
    }

    /// Stops for good, without reporting anything more; returns once the generation is no longer active.
    public func stop() async {
        stopped = true
        cancelRequested = true
        attempt?.cancel()
        await attempt?.value
        await cancelling?.value
        await generation.cancel()
        listener?.cancel()
        running = false
    }

    private func begin(_ call: @escaping @Sendable (PreviewGeneration) async -> Void) {
        guard !running, !stopped else { return }
        running = true
        begun = false
        cancelRequested = false
        let (generation, after, cancelling) = (self.generation, self.after, self.cancelling)
        attempt = Task { [weak self] in
            await after?.value
            await cancelling?.value
            guard let self, !self.cancelRequested, !Task.isCancelled else { return }
            self.begun = true
            await call(generation)
            // A cancel that came while the attempt was still setting up found nothing active to stop.
            if self.cancelRequested { await generation.cancel() }
        }
    }

    private func receive(_ event: PreviewEvent) {
        switch event {
        case .screenReady: break
        case .finished, .failed: running = false
        case .cancelled:
            // A cancel of an attempt that never began was reported already.
            guard running else { return }
            running = false
        }
        onEvent(event)
    }
}

// MARK: Pending change

/// A change asked for on the preview that has not finished: `version` is the draft the AI edits, copied from `from`.
/// Kept in `<preview>/pending-change.json`, so the preview keeps showing `from` and the change can be retried or undone
/// after the app opens again (S2).
public struct PreviewPendingChange: Codable, Equatable, Sendable {
    public var version: String
    public var from: String?
    public var request: String

    public init(version: String, from: String?, request: String) {
        self.version = version
        self.from = from
        self.request = request
    }

    public static func file(root: URL) -> URL { root.appendingPathComponent("pending-change.json") }

    /// Starts a change on `history`: this pending change is written first, then the draft is made current in history.json,
    /// so a draft is never current on disk without its request. On failure nothing is left pending.
    public static func begin(request: String, history: inout PreviewHistory) throws -> (pending: PreviewPendingChange, folder: URL) {
        let pending = PreviewPendingChange(version: history.nextVersion, from: history.current, request: request)
        try pending.save(root: history.root)
        do {
            let folder = try history.change()
            guard folder.lastPathComponent == pending.version else { throw CocoaError(.fileWriteUnknown) }
            return (pending, folder)
        } catch {
            clear(root: history.root)
            throw error
        }
    }

    /// The pending change still about `history`'s current version, or nil.
    public static func load(root: URL, history: PreviewHistory) -> PreviewPendingChange? {
        guard let data = try? Data(contentsOf: file(root: root)),
              let pending = try? JSONDecoder().decode(PreviewPendingChange.self, from: data) else { return nil }
        return pending.version == history.current ? pending : nil
    }

    public func save(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file(root: root), options: .atomic)
    }

    public static func clear(root: URL) {
        try? FileManager.default.removeItem(at: file(root: root))
    }
}

// MARK: Prompt words

/// The kind of product, as the AI reads it.
public func previewKindText(_ kind: FirstRunKind?) -> String {
    switch kind {
    case .phone: "phone app"
    case .web: "website"
    case nil: "phone app or website"
    }
}

/// One of the four looks (`light`, `dark`, `colorful`, `nature`), as the AI reads it.
public func previewLookText(_ look: String?) -> String {
    switch look {
    case "light": "light and clean: white backgrounds, soft grays, one blue accent"
    case "dark": "dark and elegant: near-black backgrounds, deep grays, gold accents"
    case "colorful": "colorful and fun: pink, yellow and turquoise, rounded shapes"
    case "nature": "nature: warm off-white, leaf and forest greens"
    default: "simple and friendly"
    }
}

/// The model passed to the chosen AI: each provider's own default.
public func previewModel(for provider: AgentProvider) -> String {
    switch provider {
    case .codex: "default" // Codex sends no model for "default"; an empty name would be sent as is
    case .claudeAgent, .antigravity: "" // no --model, and no model option set
    }
}
