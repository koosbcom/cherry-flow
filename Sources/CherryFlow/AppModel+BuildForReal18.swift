import CherryCore
import Foundation

// CF-603: "Build for real" on the first run's preview. Confirmed, it makes a private repository on the GitHub account gh is
// logged into (BuildForReal.swift), adds the project through Add project… without showing its sheet, and opens New Feature with
// the idea and the kept screens attached. It never creates or starts a card: the onboarding cards step is skipped and the
// feature stays in its interview (S4). Failures are plain sentences from the FirstRunBuild table, with Try again.

/// What the "Build for real" button needs while the app runs.
struct BuildForRealUIState {
    /// Read when the preview opens: this Mac has a dispatcher.
    var dispatcherInstalled = false
    /// The confirmation is on screen.
    var confirming = false
    var running = false
    var failure: BuildForRealFailure?
}

extension AppModel {
    /// The button shows only with a dispatcher on Cherry Flow's own board (S5).
    var buildForRealShown: Bool {
        buildForRealButtonShown(dispatcherInstalled: buildForReal18.dispatcherInstalled, onCherry: onCherry)
    }

    /// Looks for the dispatcher once, when the preview's actions appear. The sample board stands for a Mac in use.
    func checkBuildForReal() {
        buildForReal18.dispatcherInstalled = sample || Self.dispatcherInstalled()
    }

    /// The plain sentence for a failure.
    func buildForRealMessage(_ failure: BuildForRealFailure) -> String {
        switch failure {
        case .account:
            String(localized: "Cherry Flow could not reach your GitHub account. Check the internet connection and try again.", table: "FirstRunBuild", bundle: .cherry)
        case .repository:
            String(localized: "Your private repository could not be made on GitHub. Wait a moment and try again.", table: "FirstRunBuild", bundle: .cherry)
        case .notSaved:
            String(localized: "Your progress could not be saved. Check that the Mac has free space and try again.", table: "FirstRunBuild", bundle: .cherry)
        case .busy:
            String(localized: "Another project is still being added. Finish or cancel it in Add project, then try again.", table: "FirstRunBuild", bundle: .cherry)
        case .project:
            String(localized: "Your project could not be set up all the way. Try again to go on from where it stopped.", table: "FirstRunBuild", bundle: .cherry)
        case .screens:
            String(localized: "Your screens could not be attached. Check that the Mac has free space and try again.", table: "FirstRunBuild", bundle: .cherry)
        }
    }

    /// Confirmed (or Try again): runs every step, each one safe to run again.
    func buildForReal() {
        guard buildForRealShown, !buildForReal18.running, firstRunState != nil else { return }
        buildForReal18.running = true
        buildForReal18.failure = nil
        Task {
            do {
                try await buildForRealSteps()
            } catch let failure as BuildForRealFailure {
                buildForReal18.failure = failure
            } catch {
                buildForReal18.failure = .project
            }
            buildForReal18.running = false
        }
    }

    private func buildForRealSteps() async throws {
        guard let state = firstRunState else { return }
        let project: String
        if sample {
            // The sample board makes nothing on GitHub: it opens New Feature on a sample project.
            project = snapshot.projects.first ?? "Storefront"
        } else {
            let runner = setupRunner, store = FirstRunStore(folder: AppModel.support)
            let saved = store.load() ?? state
            let known = Set(knownProjects.map { $0.lowercased() })
            // A saved repository is reused as it is, and the account is not asked again.
            let plan: BuildForRealPlan = saved.repo == nil
                ? try await Task.detached {
                    let owner = try buildForRealOwner(runner: runner)
                    return buildForRealPlan(state: saved, owner: owner, taken: try buildForRealTaken(owner: owner, runner: runner).union(known))
                }.value
                : buildForRealPlan(state: saved, owner: "", taken: [])
            // The screens keep the answers in memory; after the run they hold what it saved, so a later tap never drops `repo`.
            defer { if let now = store.load() { firstRun18.state = now } }
            let repo = try await Task.detached { try runBuildForReal(plan: plan, store: store, runner: runner) }.value
            project = repo.name
            try await addBuiltProject(project, repo: repo, purpose: saved.idea)
        }
        try openBuiltFeature(project: project, description: buildForRealPlan(state: state, owner: "", taken: []).featureDescription)
    }

    /// Adds the project through Add project…'s checklist, with no sheet on screen and no onboarding cards. A draft left by an
    /// earlier try goes on from its failed step; a project already added is left as it is.
    private func addBuiltProject(_ name: String, repo: GitHubRepo, purpose: String) async throws {
        loadProjectDraft()
        guard projectBusy == nil else { throw BuildForRealFailure.busy }
        if let d = projectDraft {
            guard d.locked, let sheet = d.sheet, sameName(sheet.name, name) else { throw BuildForRealFailure.busy }
            if let failed = d.steps.first(where: { if case .failed = $0.state { true } else { false } }) {
                await retrySetupStep(failed.id)
            } else {
                await runProjectSetup()
            }
        } else if projectBook.projects.keys.contains(where: { sameName($0, name) }) {
            return
        } else {
            guard var sheet = try? addProjectSheet(from: [repo], project: name, existing: existingHere(name: name, folders: []),
                                                   owner: repo.owner).sheet else { throw BuildForRealFailure.project }
            sheet.purpose = purpose
            guard lockProjectSheet(sheet).isEmpty else { throw BuildForRealFailure.project }
            skipOnboardingCardsStep(String(localized: "Nothing is built until you plan it in New Feature.", table: "FirstRunBuild", bundle: .cherry))
            await runProjectSetup()
        }
        guard let d = projectDraft, d.steps.allSatisfy({ if case .done = $0.state { true } else if case .skipped = $0.state { true } else { false } })
        else { throw BuildForRealFailure.project }
        finishAddProject()
    }

    /// New Feature for the project, with the description and the kept screens attached, in its interview. A feature already
    /// started for the project (an earlier try) is opened instead. The Create step that proposes cards is never called.
    private func openBuiltFeature(project: String, description: String) throws {
        if let open = featureDrafts.active.first(where: { sameName($0.project, project) && $0.description == description }) {
            leaveFirstRunForFeature(open.id)
            return
        }
        let id = UUID().uuidString
        var files: [FeatureFile] = []
        if let history = firstRunPreview18.history, let version = history.saved ?? history.current {
            let folder = history.folder(of: version)
            for screen in previewScreens(in: folder) {
                guard let file = prepareFeatureFile(folder.appendingPathComponent(screen.file), draft: id, have: files) else {
                    throw BuildForRealFailure.screens
                }
                files.append(file)
            }
        }
        guard !files.isEmpty else { throw BuildForRealFailure.screens }
        startFeature(id: id, project: project, description: description, attachments: [], files: files)
        leaveFirstRunForFeature(id)
    }

    private func leaveFirstRunForFeature(_ id: String) {
        buildForReal18.confirming = false
        closeFirstRun()
        firstRunOpen = false // even after a failed save of the answers: New Feature now holds them
        openFeatureFlow(id)
    }
}
