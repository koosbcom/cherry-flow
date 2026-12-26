import CherryCore
import Foundation

// CF-600: the first-run screens in the main window (idea, kind, look), opened by --first-run or on a new Mac.
// Every answer is saved with FirstRunStore the moment it changes, so quitting anywhere resumes at the same screen (S3).

/// What the first-run screens need while the app runs.
struct FirstRunUIState {
    /// The full-window first run is on screen.
    var open = false
    /// The answers so far. Nil until the first run opens or a saved one is found.
    var state: FirstRunState?
    /// The Overview offers "Continue your idea".
    var offerContinue = false
    /// The last save failed; shown on the screen until a save works.
    var saveFailed = false
    /// Close found the answers still unsaved and said so; the next Close leaves anyway.
    var closeWarned = false
}

extension AppModel {
    /// The first run covers the window, like New Feature.
    var firstRunOpen: Bool {
        get { firstRun18.open }
        set { firstRun18.open = newValue }
    }

    var firstRunState: FirstRunState? { firstRun18.state }

    /// Nil on the sample board, which keeps its first run in memory and never reads or writes the real one.
    private var firstRunStore: FirstRunStore? { sample ? nil : FirstRunStore(folder: AppModel.support) }

    /// What the launch decision reads (S5), and the saved answers kept for the screens. The sample board has none saved.
    func loadFirstRunInputs() -> (dispatcherInstalled: Bool, hasProjects: Bool, state: FirstRunState?) {
        let saved = firstRunStore?.load()
        firstRun18.state = saved
        let dispatcherInstalled = Self.dispatcherInstalled()
        // The sample board stands for a Mac in use, so only --first-run opens it there.
        return (dispatcherInstalled || sample, Self.savedProjectsExist() || sample, saved)
    }

    /// The Overview offers "Continue your idea" when the launch says so.
    func showFirstRunLaunch(_ launch: FirstRunLaunch) {
        firstRun18.offerContinue = launch == .overviewContinue
    }

    /// True when this Mac has a dispatcher. Any kit will do: the plan says .notInstalled only when the dispatcher folder is missing.
    static func dispatcherInstalled() -> Bool {
        let dispatcher = AppModel.support.appendingPathComponent("dispatcher", isDirectory: true)
        let kit = Bundle.main.url(forResource: "task-clone", withExtension: nil, subdirectory: "kits")
            ?? dispatcher.appendingPathComponent("task-clone")
        return kitInstallPlan(dispatcher: dispatcher, kit: kit) != .notInstalled
    }

    /// Projects saved in `projects.json`, read straight away because the model reads it later.
    private static func savedProjectsExist() -> Bool {
        let file = AppModel.support.appendingPathComponent("projects.json")
        guard let data = try? Data(contentsOf: file), let book = try? JSONDecoder().decode(ProjectBook.self, from: data) else { return false }
        return !book.projects.isEmpty
    }

    /// Gets the first run ready at `step`, with the answers saved before. The caller sets `firstRunOpen`.
    func prepareFirstRun(at step: FirstRunStep) {
        let now = Date()
        var state = firstRun18.state ?? firstRunStore?.load() ?? FirstRunState(startedAt: now, updatedAt: now)
        state.step = step
        saveFirstRun(state)
        firstRun18.offerContinue = false
        if featureOpen { closeFeatureFlow() } // one full-window flow at a time
        addingProject = false
        openTask = nil
    }

    /// "Continue your idea" on the Overview.
    func continueFirstRun() {
        prepareFirstRun(at: firstRun18.state?.step ?? .idea)
        firstRunOpen = true
        showWindow()
    }

    /// Close. The answers are normally saved already; after a failed save it tries once more. If that fails too, the screen
    /// stays open with the warning, and a second Close leaves without them. True when the first run is closed, so a menu
    /// command that called it goes on only then.
    @discardableResult func closeFirstRun() -> Bool {
        guard firstRunOpen else { return true }
        if firstRun18.saveFailed, let state = firstRun18.state {
            saveFirstRun(state)
            if firstRun18.saveFailed && !firstRun18.closeWarned {
                firstRun18.closeWarned = true
                return false
            }
        }
        firstRun18.closeWarned = false
        firstRunOpen = false
        firstRun18.offerContinue = firstRun18.state != nil
        return true
    }

    func setFirstRunIdea(_ idea: String) {
        editFirstRun { $0.idea = idea }
    }

    func firstRunContinueFromIdea() {
        guard !(firstRun18.state?.idea.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) else { return }
        editFirstRun { $0.step = .kind }
    }

    func chooseFirstRunKind(_ kind: FirstRunKind) {
        editFirstRun { $0.kind = kind; $0.step = .look }
    }

    func chooseFirstRunLook(_ look: String) {
        editFirstRun { $0.look = look; $0.step = .ai }
    }

    /// CF-601: the AI picked on the AI step is connected. Keeps it, saves the connected AIs to settings, then moves to
    /// the preview, each saved at once (S3). False when settings could not be saved: the step stays on the AI screen.
    /// After Back or Close nothing is saved and nothing moves, so a check that ends late changes nothing.
    @discardableResult func firstRunAIConnected(_ provider: AgentProvider, connected: [AgentProvider]) -> Bool {
        guard firstRunAIMayFinish(open: firstRunOpen, step: firstRun18.state?.step) else { return true }
        editFirstRun { $0.provider = provider.rawValue }
        do { try saveOnboarding(connected: connected) } catch { return false }
        editFirstRun { $0.step = .generating }
        return true
    }

    /// The screen before this one; the generating screen is skipped on the way back.
    func firstRunBack() {
        editFirstRun { state in
            switch state.step {
            case .idea: break
            case .kind: state.step = .idea
            case .look: state.step = .kind
            case .ai: state.step = .look
            case .generating, .preview: state.step = .ai
            }
        }
    }

    func editFirstRun(_ change: (inout FirstRunState) -> Void) {
        let now = Date()
        var state = firstRun18.state ?? FirstRunState(startedAt: now, updatedAt: now)
        let before = state
        change(&state)
        guard state != before else { return }
        state.updatedAt = now
        saveFirstRun(state)
    }

    /// Saved on every change, not only on quit (S3). The sample board keeps it in memory.
    private func saveFirstRun(_ state: FirstRunState) {
        firstRun18.state = state
        guard let store = firstRunStore else { return }
        do {
            try store.save(state)
            firstRun18.saveFailed = false
            firstRun18.closeWarned = false
        } catch {
            firstRun18.saveFailed = true
        }
    }
}
