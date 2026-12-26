import CherryCore
import Foundation

// CF-602: the first run's generating and preview steps. The screens appear one by one, and the preview can be changed,
// undone, kept or started over. Where the step picks up comes from previewResume (S2, S3); every change, undo and keep
// writes history.json at once through PreviewHistory, and an unfinished change is kept in pending-change.json. The rules
// and the attempts (PreviewRun) live in CherryCore; this file only calls them.

/// Why the preview step cannot go on, beyond the AI's own failures.
enum FirstRunPreviewProblem: Equatable {
    /// No AI was chosen.
    case noAI
    /// The screens on disk could not be read.
    case unreadable
    /// A change, undo, keep or start over could not be written.
    case notKept
}

/// What the generating and preview steps need while the app runs.
struct FirstRunPreviewUIState {
    var history: PreviewHistory?
    /// The generation of the open step, with its one listener.
    var run: PreviewRun?
    /// The stop of the run left behind; the next run waits for it.
    var stopping: Task<Void, Never>?
    /// The version folder the AI is writing.
    var folder: URL?
    /// Screens ready so far in `folder`, by the rule the engine reports them with.
    var ready: [PreviewScreen] = []
    /// How many screens `telas.json` lists, once it is written.
    var total: Int?
    var running = false
    var failure: PreviewFailure?
    /// Cancel was pressed.
    var stopped = false
    /// A change asked for on the preview that has not finished. The preview shows the version it started from until it does.
    var pending: PreviewPendingChange?
    var problem: FirstRunPreviewProblem?
}

extension AppModel {
    /// The sample board keeps its preview in a temporary folder and never touches the real one.
    private var firstRunPreviewRoot: URL {
        let support = sample ? FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-sample", isDirectory: true) : AppModel.support
        return PreviewHistory.folder(support: support)
    }

    /// The version the preview shows: the current one, or the one an unfinished change started from.
    var firstRunShownVersion: String? {
        if let pending = firstRunPreview18.pending { return pending.from }
        return firstRunPreview18.history?.current
    }

    /// Undo goes back a version, or drops an unfinished change.
    var firstRunPreviewCanUndo: Bool {
        guard let history = firstRunPreview18.history, let current = history.current, !firstRunPreview18.running else { return false }
        if firstRunPreview18.pending != nil { return true }
        return history.parents[current] != nil || (history.versions.firstIndex(of: current) ?? 0) > 0
    }

    /// The shown version is the kept one.
    var firstRunPreviewKept: Bool {
        guard let shown = firstRunShownVersion else { return false }
        return firstRunPreview18.history?.saved == shown
    }

    /// Keep marks the current version, so it waits while a change is unfinished: the person would keep a draft they can't see.
    var firstRunPreviewCanKeep: Bool {
        !firstRunPreview18.running && firstRunPreview18.pending == nil && !firstRunPreviewKept
    }

    /// "Your idea" on the Overview shows when the launch decision would say `.overviewIdea`: the first run reached the preview.
    var firstRunOffersIdea: Bool {
        !firstRunOpen && firstRunLaunch(arguments: [], dispatcherInstalled: true, hasProjects: true, state: firstRunState) == .overviewIdea
    }

    /// "Your idea" on the Overview: the preview, at the current version.
    func openFirstRunIdea() {
        prepareFirstRun(at: .preview)
        firstRunOpen = true
        showWindow()
    }

    // MARK: Opening and leaving the step

    /// The step opened: pick up where previewResume says (S2, S3). Does nothing while a generation already runs.
    func openFirstRunPreviewStep() {
        guard !firstRunPreview18.running else { return }
        let root = firstRunPreviewRoot
        let history: PreviewHistory
        do {
            history = try PreviewHistory.load(root: root)
        } catch {
            firstRunPreview18.problem = .unreadable
            return
        }
        firstRunPreview18.history = history
        firstRunPreview18.problem = nil
        firstRunPreview18.pending = PreviewPendingChange.load(root: root, history: history)
        switch previewResume(state: firstRunState, history: history) {
        case .startGeneration:
            PreviewPendingChange.clear(root: root)
            firstRunPreview18.pending = nil
            if firstRunState?.step != .generating { editFirstRun { $0.step = .generating } }
            startFirstRunGeneration()
        case .retryGeneration(let version, let readyScreens):
            firstRunPreview18.ready = readyScreens
            launchFirstRun(folder: history.folder(of: version), prompt: firstRunPreviewPrompt()) { $0.retry() }
        case .showPreview:
            break // an unfinished change waits for Try again or Undo
        }
    }

    /// The step closed (Back, Close or a new screen): the AI stops, and opening the step again picks up (S3).
    func leaveFirstRunPreviewStep() {
        let stopping = stopFirstRunRun()
        firstRunPreview18 = FirstRunPreviewUIState()
        firstRunPreview18.stopping = stopping
    }

    /// Stops the open run, if any, after any earlier stop. The next run waits for the returned task.
    private func stopFirstRunRun() -> Task<Void, Never>? {
        guard let old = firstRunPreview18.run else { return firstRunPreview18.stopping }
        firstRunPreview18.run = nil
        let previous = firstRunPreview18.stopping
        let stopping = Task { @MainActor in
            await previous?.value
            await old.stop()
        }
        firstRunPreview18.stopping = stopping
        return stopping
    }

    // MARK: Generating

    private func firstRunPreviewPrompt() -> String {
        let state = firstRunState
        return previewPrompt(idea: state?.idea ?? "", kind: previewKindText(state?.kind), look: previewLookText(state?.look),
                             language: firstRunPreviewLanguage)
    }

    /// The language the screens are written in: the app's own.
    private var firstRunPreviewLanguage: String {
        (Bundle.cherry.preferredLocalizations.first ?? "en").hasPrefix("pt") ? "pt-BR" : "en"
    }

    /// The first version: a new folder recorded in history.json, then the AI fills it.
    private func startFirstRunGeneration() {
        guard var history = firstRunPreview18.history else { return }
        let folder: URL
        do {
            folder = try history.change()
        } catch {
            firstRunPreview18.problem = .notKept
            return
        }
        firstRunPreview18.history = history
        firstRunPreview18.ready = []
        launchFirstRun(folder: folder, prompt: firstRunPreviewPrompt()) { $0.start() }
    }

    /// A new run with the chosen AI writing into `folder`, begun by `begin` once the run it replaces has stopped.
    private func launchFirstRun(folder: URL, prompt: String, begin: (PreviewRun) -> Void) {
        guard let provider = firstRunState?.provider.flatMap(AgentProvider.init(rawValue:)) else {
            firstRunPreview18.problem = .noAI
            return
        }
        let after = stopFirstRunRun()
        let generation = PreviewGeneration(driver: agentDriver(for: provider), folder: folder, prompt: prompt,
                                           model: previewModel(for: provider), effort: .medium, language: firstRunPreviewLanguage)
        let run = PreviewRun(generation: generation, after: after) { [weak self] event in
            guard let self, self.firstRunPreview18.run?.generation === generation else { return }
            self.firstRunPreviewEvent(event)
        }
        firstRunPreview18.run = run
        firstRunPreview18.folder = folder
        firstRunPreview18.total = nil
        markFirstRunRunning()
        begin(run)
    }

    private func markFirstRunRunning() {
        firstRunPreview18.running = true
        firstRunPreview18.failure = nil
        firstRunPreview18.stopped = false
        firstRunPreview18.problem = nil
        refreshFirstRunScreens()
    }

    private func firstRunPreviewEvent(_ event: PreviewEvent) {
        switch event {
        case .screenReady:
            refreshFirstRunScreens()
        case .finished:
            refreshFirstRunScreens()
            firstRunPreview18.running = false
            if firstRunPreview18.pending != nil {
                PreviewPendingChange.clear(root: firstRunPreviewRoot)
                firstRunPreview18.pending = nil
            }
            if firstRunState?.step == .generating { editFirstRun { $0.step = .preview } }
        case .failed(let failure):
            firstRunPreview18.running = false
            firstRunPreview18.failure = failure
        case .cancelled:
            firstRunPreview18.running = false
            firstRunPreview18.stopped = true
        }
    }

    private func refreshFirstRunScreens() {
        guard let folder = firstRunPreview18.folder else { return }
        firstRunPreview18.ready = previewReadyScreens(in: folder)
        let listed = previewScreens(in: folder, validOnly: false).count
        firstRunPreview18.total = listed > 0 ? listed : nil
    }

    /// Cancel: the AI stops, or never begins if it was still waiting, and the screens made so far stay.
    func cancelFirstRunGeneration() {
        guard firstRunPreview18.running else { return }
        firstRunPreview18.run?.cancel()
    }

    /// Try again, after a failure or a cancel. The first version goes on in its folder; an unfinished change starts again from
    /// the version it was asked on, so screens copied before the change are never kept as if done.
    func retryFirstRunGeneration() {
        guard !firstRunPreview18.running else { return }
        if let pending = firstRunPreview18.pending {
            changeFirstRunPreview(pending.request)
        } else if let run = firstRunPreview18.run {
            markFirstRunRunning()
            run.retry()
        } else {
            openFirstRunPreviewStep()
        }
    }

    // MARK: The preview

    /// Change: a new version copied from the shown one, recorded in history.json and pending-change.json at once, that the AI
    /// then edits (S2). The preview keeps showing the version it came from until the change finishes. An unfinished change is
    /// dropped first.
    func changeFirstRunPreview(_ request: String) {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !firstRunPreview18.running, var history = firstRunPreview18.history else { return }
        let root = firstRunPreviewRoot
        let folder: URL
        do {
            if firstRunPreview18.pending != nil { try history.undo() }
            let from = history.current
            folder = try history.change()
            guard let draft = history.current else { return }
            do {
                try PreviewPendingChange(version: draft, from: from, request: request).save(root: root)
            } catch {
                try? history.undo()
                throw error
            }
            firstRunPreview18.pending = PreviewPendingChange(version: draft, from: from, request: request)
        } catch {
            firstRunPreview18.history = history
            firstRunPreview18.problem = .notKept
            return
        }
        firstRunPreview18.history = history
        let prompt = previewChangePrompt(request: request, language: firstRunPreviewLanguage)
        launchFirstRun(folder: folder, prompt: prompt) { $0.start() }
    }

    /// Undo: back to the version before, or drops an unfinished change, written to history.json at once (S2).
    func undoFirstRunPreview() {
        guard firstRunPreviewCanUndo else { return }
        guard editFirstRunHistory({ try $0.undo() }) else { return }
        if firstRunPreview18.pending != nil {
            PreviewPendingChange.clear(root: firstRunPreviewRoot)
            firstRunPreview18.pending = nil
        }
        _ = stopFirstRunRun()
        firstRunPreview18.failure = nil
        firstRunPreview18.stopped = false
    }

    /// Keep: marks the shown version as the one to keep, written to history.json at once (S2).
    func keepFirstRunPreview() {
        guard firstRunPreviewCanKeep else { return }
        editFirstRunHistory { try $0.save() }
    }

    /// Start over, once confirmed: every version is deleted and the first run goes back to the idea, answers kept.
    func restartFirstRunPreview() {
        guard !firstRunPreview18.running, editFirstRunHistory({ try $0.restart() }) else { return }
        PreviewPendingChange.clear(root: firstRunPreviewRoot)
        leaveFirstRunPreviewStep()
        editFirstRun { $0.step = .idea }
    }

    @discardableResult private func editFirstRunHistory(_ change: (inout PreviewHistory) throws -> Void) -> Bool {
        guard var history = firstRunPreview18.history else { return false }
        do {
            try change(&history)
        } catch {
            firstRunPreview18.problem = .notKept
            return false
        }
        firstRunPreview18.history = history
        firstRunPreview18.problem = nil
        return true
    }
}
