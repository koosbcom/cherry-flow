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

/// Runs the AI for the preview screen. Every attempt (the first, and each Try again) gets a fresh `PreviewGeneration` from
/// `make`, so its own event stream and its own listener; a stream whose listener was cancelled is never read again. An
/// attempt waits for `after` (the run it replaces stopping) and for the previous attempt's cancel before it begins, and a
/// cancel stops it whether it is still waiting, beginning or under way.
@MainActor public final class PreviewRun {
    /// The current attempt's generation.
    public private(set) var generation: PreviewGeneration?
    /// An attempt was asked for and has not ended (finished, failed or cancelled).
    public private(set) var running = false

    private let make: @MainActor () -> PreviewGeneration
    private let after: Task<Void, Never>?
    private let onEvent: @MainActor (PreviewEvent) -> Void
    private var listener: Task<Void, Never>?
    private var attempt: Task<Void, Never>?
    /// The cancel in flight, if any. `stop()` and the next attempt wait for it, so nothing new starts while the driver is
    /// still interrupting.
    private var cancelling: Task<Void, Never>?
    /// Bumped by every attempt; a listener only reports for its own.
    private var attemptID = 0
    /// The attempt reached its generation: from here only the generation itself reports `.cancelled`.
    private var begun = false
    private var cancelRequested = false
    private var stopped = false

    public init(after: Task<Void, Never>?, make: @escaping @MainActor () -> PreviewGeneration,
                onEvent: @escaping @MainActor (PreviewEvent) -> Void) {
        self.after = after
        self.make = make
        self.onEvent = onEvent
    }

    /// The first attempt.
    public func start() { begin { await $0.start() } }

    /// Goes on in the same folder after a failure or a cancel, keeping the screens made, with a fresh generation.
    public func retry() { begin { await $0.retry() } }

    /// Stops the attempt. One still waiting to begin never begins and reports `.cancelled` here.
    public func cancel() {
        guard running, !cancelRequested, !stopped else { return }
        cancelRequested = true
        if begun, let generation {
            let previous = cancelling
            cancelling = Task {
                await previous?.value
                await generation.cancel()
            }
        } else {
            attempt?.cancel()
            running = false
            endListener()
            onEvent(.cancelled)
        }
    }

    /// Stops for good, without reporting anything more; returns once no attempt is active.
    public func stop() async {
        stopped = true
        cancelRequested = true
        attempt?.cancel()
        await attempt?.value
        await cancelling?.value
        await generation?.cancel()
        endListener()
        running = false
    }

    /// Ends the current attempt's listener. Its stream gets nothing more, and the generation and its driver are no longer
    /// held by a task still waiting on them.
    private func endListener() {
        listener?.cancel()
        listener = nil
    }

    private func begin(_ call: @escaping @Sendable (PreviewGeneration) async -> Void) {
        guard !running, !stopped else { return }
        running = true
        begun = false
        cancelRequested = false
        attemptID += 1
        let id = attemptID
        let (previous, after, cancelling) = (generation, self.after, self.cancelling)
        let generation = make()
        self.generation = generation
        // The previous attempt's stream is done with; its listener goes, and this attempt reads only its own stream.
        listener?.cancel()
        listener = Task { [weak self] in
            for await event in generation.events {
                guard let self, !self.stopped, self.attemptID == id else { return }
                self.receive(event)
            }
        }
        attempt = Task { [weak self] in
            await after?.value
            await cancelling?.value
            await previous?.cancel() // already ended in practice; makes sure it is not active
            guard let self, !self.cancelRequested, !Task.isCancelled, self.attemptID == id else { return }
            self.begun = true
            await call(generation)
            // A cancel that came while the attempt was still setting up found nothing active to stop.
            if self.cancelRequested { await generation.cancel() }
        }
    }

    private func receive(_ event: PreviewEvent) {
        switch event {
        case .screenReady: break
        case .finished, .failed:
            running = false
            endListener() // the attempt is over; a retry gets a fresh generation and listener
        case .cancelled:
            // A cancel of an attempt that never began was reported already.
            guard running else { return }
            running = false
            endListener()
        }
        onEvent(event)
    }
}

// MARK: Edits

private let draftPrefix = "draft-"

/// Deletes every draft left by an edit that failed, was cancelled or was cut short by quitting. Nothing there is fine.
public func previewDiscardDrafts(root: URL) {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    for name in names where name.hasPrefix(draftPrefix) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
    }
}

/// Starts an edit: a new draft folder beside the versions, holding a copy of the current version. It is never listed in
/// `history.json`, which is not touched.
public func previewBeginEdit(history: PreviewHistory) throws -> URL {
    guard let current = history.currentFolder else { throw CocoaError(.fileNoSuchFile) }
    let draft = history.root.appendingPathComponent(draftPrefix + UUID().uuidString, isDirectory: true)
    try FileManager.default.copyItem(at: current, to: draft)
    return draft
}

/// How an edit ended.
public enum PreviewEditOutcome: Equatable, Sendable {
    /// The draft passed the check and is now `version`, current in `history.json`.
    case applied(version: String)
    /// The draft was deleted; `current` is as it was. Nil when the edit was cancelled.
    case discarded(PreviewFailure?)
}

/// Ends an edit on its last event. Only a finished `draft` whose screens pass the check becomes a version, recorded in
/// `history.json` as the new current one; on a failure, a cancel or a draft with too few valid screens, the draft is deleted
/// and the history is left as it was. Nil for `.screenReady`, which ends nothing.
public func previewEndEdit(_ event: PreviewEvent, draft: URL, history: inout PreviewHistory) -> PreviewEditOutcome? {
    let discard = { try? FileManager.default.removeItem(at: draft) }
    switch event {
    case .screenReady:
        return nil
    case .failed(let failure):
        discard()
        return .discarded(failure)
    case .cancelled:
        discard()
        return .discarded(nil)
    case .finished:
        guard previewScreens(in: draft).count >= previewMinScreens, previewEntryScreen(in: draft) != nil else {
            discard()
            return .discarded(.invalidResponse)
        }
        var updated = history
        do {
            // The new version is the draft itself, moved in place of the copy `change` would make.
            try updated.change(copying: { _, target in try FileManager.default.moveItem(at: draft, to: target) },
                               removing: { try FileManager.default.removeItem(at: $0) })
        } catch {
            discard()
            return .discarded(.invalidResponse)
        }
        guard let version = updated.current else { return .discarded(.invalidResponse) }
        history = updated
        return .applied(version: version)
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
