import CherryCore
import Foundation

// CF-602: the first run's generating and preview steps. The screens appear one by one, and the preview can be changed,
// undone, kept or started over. Where the step picks up comes from previewResume (S2, S3); undo and keep write
// history.json at once through PreviewHistory. A change works in a draft folder and becomes a version in history.json only
// once it has finished and passed the check; otherwise the draft is deleted and nothing changes. The rules and the attempts
// (PreviewRun) live in CherryCore; this file only calls them.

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
    /// The AI at work for the open step: the first generation, or a change.
    var run: PreviewRun?
    /// Tells this run's events from a replaced run's.
    var runToken: UUID?
    /// The stop of the run left behind; the next run waits for it.
    var stopping: Task<Void, Never>?
    /// The folder the AI is writing: a version while generating, the draft while changing.
    var folder: URL?
    /// Screens ready so far in `folder`, by the rule the engine reports them with.
    var ready: [PreviewScreen] = []
    /// How many screens `telas.json` lists, once it is written.
    var total: Int?
    var running = false
    /// The run is a change on the preview, working in the draft.
    var editing = false
    var failure: PreviewFailure?
    /// Cancel was pressed.
    var stopped = false
    /// The text of "What do you want to change?". Kept after a change fails, so pressing Change again tries it again.
    var request = ""
    /// The request the running change was asked with; only that text is cleared when it goes through.
    var submitted: String?
    var problem: FirstRunPreviewProblem?
}

extension AppModel {
    /// The sample board keeps its preview in a temporary folder and never touches the real one.
    private var firstRunPreviewRoot: URL {
        let support = sample ? FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-sample", isDirectory: true) : AppModel.support
        return PreviewHistory.folder(support: support)
    }

    /// The version the preview shows: always the current one in history.json.
    var firstRunShownVersion: String? { firstRunPreview18.history?.current }

    var firstRunPreviewCanUndo: Bool {
        guard let history = firstRunPreview18.history, let current = history.current, !firstRunPreview18.running else { return false }
        return history.parents[current] != nil || (history.versions.firstIndex(of: current) ?? 0) > 0
    }

    /// The shown version is the kept one.
    var firstRunPreviewKept: Bool {
        guard let shown = firstRunShownVersion else { return false }
        return firstRunPreview18.history?.saved == shown
    }

    var firstRunPreviewCanKeep: Bool {
        !firstRunPreview18.running && firstRunShownVersion != nil && !firstRunPreviewKept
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

    /// The step opened: pick up where previewResume says (S2, S3). A draft left by a change cut short is deleted, so the
    /// preview opens at the current version. Does nothing while the AI already runs.
    func openFirstRunPreviewStep() {
        guard !firstRunPreview18.running else { return }
        let root = firstRunPreviewRoot
        previewDiscardDrafts(root: root)
        let history: PreviewHistory
        do {
            history = try PreviewHistory.load(root: root)
        } catch {
            firstRunPreview18.problem = .unreadable
            return
        }
        firstRunPreview18.history = history
        firstRunPreview18.problem = nil
        switch previewResume(state: firstRunState, history: history) {
        case .startGeneration:
            if firstRunState?.step != .generating { editFirstRun { $0.step = .generating } }
            startFirstRunGeneration()
        case .retryGeneration(let version, let readyScreens):
            firstRunPreview18.ready = readyScreens
            launchFirstRun(folder: history.folder(of: version), prompt: firstRunPreviewPrompt(), editing: false) { $0.retry() }
        case .showPreview:
            break
        }
    }

    /// The step closed (Back, Close or a new screen): the AI stops, a change's draft is deleted, and opening the step again
    /// picks up (S3).
    func leaveFirstRunPreviewStep() {
        let draft = firstRunPreview18.editing ? firstRunPreview18.folder : nil
        let stopping = stopFirstRunRun()
        firstRunPreview18 = FirstRunPreviewUIState()
        if let draft {
            // Only this edit's own draft, once its AI has stopped writing there.
            firstRunPreview18.stopping = Task { @MainActor in
                await stopping?.value
                try? FileManager.default.removeItem(at: draft)
            }
        } else {
            firstRunPreview18.stopping = stopping
        }
    }

    /// Stops the open run, if any, after any earlier stop. The next run waits for the returned task.
    private func stopFirstRunRun() -> Task<Void, Never>? {
        guard let old = firstRunPreview18.run else { return firstRunPreview18.stopping }
        firstRunPreview18.run = nil
        firstRunPreview18.runToken = nil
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
        launchFirstRun(folder: folder, prompt: firstRunPreviewPrompt(), editing: false) { $0.start() }
    }

    /// A new run with the chosen AI writing into `folder`, begun by `begin` once the run it replaces has stopped. Every attempt
    /// of the run gets a fresh generation, with its own driver and event stream.
    private func launchFirstRun(folder: URL, prompt: String, editing: Bool, begin: (PreviewRun) -> Void) {
        guard let provider = firstRunState?.provider.flatMap(AgentProvider.init(rawValue:)) else {
            firstRunPreview18.problem = .noAI
            return
        }
        let after = stopFirstRunRun()
        let language = firstRunPreviewLanguage
        let token = UUID()
        let run = PreviewRun(after: after, make: {
            PreviewGeneration(driver: agentDriver(for: provider), folder: folder, prompt: prompt,
                              model: previewModel(for: provider), effort: .medium, language: language)
        }, onEvent: { [weak self] event in
            guard let self, self.firstRunPreview18.runToken == token else { return }
            self.firstRunPreviewEvent(event)
        })
        firstRunPreview18.run = run
        firstRunPreview18.runToken = token
        firstRunPreview18.folder = folder
        firstRunPreview18.editing = editing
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
        if firstRunPreview18.editing {
            firstRunEditEvent(event)
            return
        }
        switch event {
        case .screenReady:
            refreshFirstRunScreens()
        case .finished:
            refreshFirstRunScreens()
            firstRunPreview18.running = false
            if firstRunState?.step == .generating { editFirstRun { $0.step = .preview } }
        case .failed(let failure):
            firstRunPreview18.running = false
            firstRunPreview18.failure = failure
        case .cancelled:
            firstRunPreview18.running = false
            firstRunPreview18.stopped = true
        }
    }

    /// A change's events: only a finished draft that passes the check becomes the new current version. Anything else deletes
    /// the draft and leaves the preview as it was, with the request still in the field.
    private func firstRunEditEvent(_ event: PreviewEvent) {
        guard var history = firstRunPreview18.history, let draft = firstRunPreview18.folder,
              let outcome = previewEndEdit(event, draft: draft, history: &history) else { return }
        firstRunPreview18.history = history
        firstRunPreview18.running = false
        firstRunPreview18.editing = false
        firstRunPreview18.folder = nil
        // An edit is never retried from its draft, which is gone; Change starts again from the current version.
        firstRunPreview18.run = nil
        firstRunPreview18.runToken = nil
        defer { firstRunPreview18.submitted = nil }
        switch outcome {
        case .applied:
            if firstRunPreview18.request == firstRunPreview18.submitted { firstRunPreview18.request = "" }
        case .discarded(let failure?):
            firstRunPreview18.failure = failure
        case .discarded(nil):
            firstRunPreview18.stopped = true
        }
    }

    private func refreshFirstRunScreens() {
        guard let folder = firstRunPreview18.folder else { return }
        firstRunPreview18.ready = previewReadyScreens(in: folder)
        let listed = previewScreens(in: folder, validOnly: false).count
        firstRunPreview18.total = listed > 0 ? listed : nil
    }

    /// Cancel: the AI stops, or never begins if it was still waiting.
    func cancelFirstRunGeneration() {
        guard firstRunPreview18.running else { return }
        firstRunPreview18.run?.cancel()
    }

    /// Try again on the generating step, after a failure or a cancel: goes on in the same folder with a fresh generation.
    func retryFirstRunGeneration() {
        guard !firstRunPreview18.running, !firstRunPreview18.editing else { return }
        if let run = firstRunPreview18.run {
            markFirstRunRunning()
            run.retry()
        } else {
            openFirstRunPreviewStep()
        }
    }

    // MARK: The preview

    /// Change: the AI edits a draft copied from the current version. history.json changes only when the draft has finished and
    /// passed the check (S2).
    func changeFirstRunPreview() {
        let request = firstRunPreview18.request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !firstRunPreview18.running, let history = firstRunPreview18.history else { return }
        let draft: URL
        do {
            draft = try previewBeginEdit(history: history)
        } catch {
            firstRunPreview18.problem = .notKept
            return
        }
        let prompt = previewChangePrompt(request: request, language: firstRunPreviewLanguage)
        firstRunPreview18.submitted = firstRunPreview18.request
        launchFirstRun(folder: draft, prompt: prompt, editing: true) { $0.start() }
        if !firstRunPreview18.editing { try? FileManager.default.removeItem(at: draft) } // no AI chosen
    }

    /// Undo: back to the version before in history.json, written at once (S2).
    func undoFirstRunPreview() {
        guard firstRunPreviewCanUndo else { return }
        guard editFirstRunHistory({ try $0.undo() }) else { return }
        firstRunPreview18.failure = nil
        firstRunPreview18.stopped = false
    }

    /// Keep: marks the current version, the one shown, as the one to keep, written to history.json at once (S2).
    func keepFirstRunPreview() {
        guard firstRunPreviewCanKeep else { return }
        editFirstRunHistory { try $0.save() }
    }

    /// Start over, once confirmed: every version is deleted and the first run goes back to the idea, answers kept.
    func restartFirstRunPreview() {
        guard !firstRunPreview18.running, editFirstRunHistory({ try $0.restart() }) else { return }
        previewDiscardDrafts(root: firstRunPreviewRoot)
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
