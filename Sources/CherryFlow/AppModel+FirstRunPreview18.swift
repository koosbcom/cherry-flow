import CherryCore
import Foundation

// CF-602: the first run's generating and preview steps. The screens appear one by one, and the preview can be changed,
// undone, kept or started over. Where the step picks up comes from previewResume (S2, S3); every change, undo and keep
// writes history.json at once through PreviewHistory. The rules live in CherryCore; this file only calls them.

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
    var generation: PreviewGeneration?
    var listener: Task<Void, Never>?
    /// The cancel of a generation left behind; the next one waits for it.
    var stopping: Task<Void, Never>?
    /// The version folder the AI is writing.
    var folder: URL?
    /// Valid screens in `folder`, in order.
    var ready: [PreviewScreen] = []
    /// How many screens `telas.json` lists, once it is written.
    var total: Int?
    var running = false
    var failure: PreviewFailure?
    /// Cancel was pressed.
    var stopped = false
    /// A change asked for on the preview is being made; the preview keeps showing `changeFrom` meanwhile.
    var changing = false
    var changeFrom: String?
    var problem: FirstRunPreviewProblem?
}

extension AppModel {
    /// The sample board keeps its preview in a temporary folder and never touches the real one.
    private var firstRunPreviewRoot: URL {
        let support = sample ? FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-sample", isDirectory: true) : AppModel.support
        return PreviewHistory.folder(support: support)
    }

    /// The version the preview shows: the current one, or the one a running change started from.
    var firstRunShownVersion: String? {
        firstRunPreview18.changing ? firstRunPreview18.changeFrom : firstRunPreview18.history?.current
    }

    var firstRunPreviewCanUndo: Bool {
        guard let history = firstRunPreview18.history, let current = history.current, !firstRunPreview18.running else { return false }
        return history.parents[current] != nil || (history.versions.firstIndex(of: current) ?? 0) > 0
    }

    var firstRunPreviewKept: Bool {
        guard let history = firstRunPreview18.history else { return false }
        return history.current != nil && history.saved == history.current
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
        let history: PreviewHistory
        do {
            history = try PreviewHistory.load(root: firstRunPreviewRoot)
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
            let folder = history.folder(of: version)
            firstRunPreview18.ready = readyScreens
            guard let generation = makeFirstRunGeneration(folder: folder, prompt: firstRunPreviewPrompt()) else { return }
            run(generation) { await generation.retry() }
        case .showPreview:
            break
        }
    }

    /// The step closed (Back, Close or a new screen): the AI stops, and opening the step again retries (S3).
    func leaveFirstRunPreviewStep() {
        let generation = firstRunPreview18.generation
        firstRunPreview18.listener?.cancel()
        firstRunPreview18 = FirstRunPreviewUIState()
        if let generation { firstRunPreview18.stopping = Task { await generation.cancel() } }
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
        guard let generation = makeFirstRunGeneration(folder: folder, prompt: firstRunPreviewPrompt()) else { return }
        run(generation) { await generation.start() }
    }

    /// A generation with the chosen AI, writing into `folder`. Nil, with the problem shown, when no AI was chosen.
    private func makeFirstRunGeneration(folder: URL, prompt: String) -> PreviewGeneration? {
        guard let provider = firstRunState?.provider.flatMap(AgentProvider.init(rawValue:)) else {
            firstRunPreview18.problem = .noAI
            return nil
        }
        firstRunPreview18.folder = folder
        firstRunPreview18.total = nil
        return PreviewGeneration(driver: agentDriver(for: provider), folder: folder, prompt: prompt,
                                 model: previewModel(for: provider), effort: .medium, language: firstRunPreviewLanguage)
    }

    /// Listens to `generation`, then runs `begin` once any earlier generation has stopped.
    private func run(_ generation: PreviewGeneration, begin: @escaping @Sendable () async -> Void) {
        firstRunPreview18.listener?.cancel()
        firstRunPreview18.generation = generation
        firstRunPreview18.running = true
        firstRunPreview18.failure = nil
        firstRunPreview18.stopped = false
        refreshFirstRunScreens()
        let stopping = firstRunPreview18.stopping
        firstRunPreview18.stopping = nil
        firstRunPreview18.listener = Task { [weak self] in
            await stopping?.value
            await begin()
            for await event in generation.events {
                guard let self, !Task.isCancelled, self.firstRunPreview18.generation === generation else { return }
                self.firstRunPreviewEvent(event)
            }
        }
    }

    private func firstRunPreviewEvent(_ event: PreviewEvent) {
        switch event {
        case .screenReady:
            refreshFirstRunScreens()
        case .finished:
            refreshFirstRunScreens()
            firstRunPreview18.running = false
            firstRunPreview18.changing = false
            firstRunPreview18.changeFrom = nil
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
        firstRunPreview18.ready = previewScreens(in: folder)
        let listed = previewScreens(in: folder, validOnly: false).count
        firstRunPreview18.total = listed > 0 ? listed : nil
    }

    /// Cancel: the AI stops and the screens made so far stay.
    func cancelFirstRunGeneration() {
        guard let generation = firstRunPreview18.generation, firstRunPreview18.running else { return }
        Task { await generation.cancel() }
    }

    /// Try again, after a failure or a cancel: goes on in the same folder.
    func retryFirstRunGeneration() {
        guard !firstRunPreview18.running else { return }
        guard let generation = firstRunPreview18.generation else {
            openFirstRunPreviewStep()
            return
        }
        run(generation) { await generation.retry() }
    }

    // MARK: The preview

    /// Change: a new version, copied from the shown one and recorded in history.json at once, that the AI then edits (S2).
    func changeFirstRunPreview(_ request: String) {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !firstRunPreview18.running, var history = firstRunPreview18.history else { return }
        let from = history.current
        let folder: URL
        do {
            folder = try history.change()
        } catch {
            firstRunPreview18.problem = .notKept
            return
        }
        firstRunPreview18.history = history
        firstRunPreview18.problem = nil
        firstRunPreview18.changing = true
        firstRunPreview18.changeFrom = from
        let prompt = previewChangePrompt(request: request, language: firstRunPreviewLanguage)
        guard let generation = makeFirstRunGeneration(folder: folder, prompt: prompt) else { return }
        run(generation) { await generation.start() }
    }

    /// Undo: back to the version before, written to history.json at once (S2).
    func undoFirstRunPreview() {
        guard firstRunPreviewCanUndo else { return }
        editFirstRunHistory { try $0.undo() }
        firstRunPreview18.failure = nil
        firstRunPreview18.stopped = false
        firstRunPreview18.changing = false
        firstRunPreview18.changeFrom = nil
        firstRunPreview18.generation = nil
    }

    /// Keep: marks the shown version as the one to keep, written to history.json at once (S2).
    func keepFirstRunPreview() {
        guard !firstRunPreview18.running else { return }
        editFirstRunHistory { try $0.save() }
    }

    /// Start over, once confirmed: every version is deleted and the first run goes back to the idea, answers kept.
    func restartFirstRunPreview() {
        guard editFirstRunHistory({ try $0.restart() }) else { return }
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
