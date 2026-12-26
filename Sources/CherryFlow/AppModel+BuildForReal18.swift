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

    /// Confirmed (or Try again): runs every step, each one safe to run again. The screens shown now are copied for the
    /// feature before anything waits, so closing or changing the preview meanwhile changes nothing (F5).
    func buildForReal() {
        guard buildForRealShown, !buildForReal18.running, let state = firstRunState else { return }
        buildForReal18.failure = nil
        let id = UUID().uuidString
        guard let files = buildForRealScreens(draft: id) else {
            buildForReal18.failure = .screens
            return
        }
        let description = buildForRealPlan(state: state, owner: "", taken: []).featureDescription
        buildForReal18.running = true
        Task {
            do {
                try await buildForRealSteps(state: state, feature: id, files: files, description: description)
            } catch let failure as BuildForRealFailure {
                dropBuildForRealScreens(id)
                buildForReal18.failure = failure
            } catch {
                dropBuildForRealScreens(id)
                buildForReal18.failure = .project
            }
            buildForReal18.running = false
        }
    }

    /// Copies the kept version's screens (the shown one when none is kept) for the feature `draft`. Nil when there is none or
    /// one could not be copied.
    private func buildForRealScreens(draft: String) -> [FeatureFile]? {
        guard let history = firstRunPreview18.history, let version = history.saved ?? history.current else { return nil }
        let folder = history.folder(of: version)
        var files: [FeatureFile] = []
        for screen in previewScreens(in: folder) {
            guard let file = prepareFeatureFile(folder.appendingPathComponent(screen.file), draft: draft, have: files) else {
                dropBuildForRealScreens(draft)
                return nil
            }
            files.append(file)
        }
        return files.isEmpty ? nil : files
    }

    /// Removes copies made for a feature that was not started.
    private func dropBuildForRealScreens(_ draft: String) {
        guard !sample, featureDraft(draft) == nil else { return }
        try? FileManager.default.removeItem(at: featureFileFolder(base: AppModel.support, draft: draft))
    }

    private func buildForRealSteps(state: FirstRunState, feature: String, files: [FeatureFile], description: String) async throws {
        let project: String
        if sample {
            // The sample board makes nothing on GitHub: it opens New Feature on a sample project.
            project = snapshot.projects.first ?? "Storefront"
        } else {
            let runner = setupRunner, store = FirstRunStore(folder: AppModel.support)
            let saved = store.load() ?? state
            let known = buildForRealKnownNames()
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
            project = try await addBuiltProject(repo: repo, purpose: saved.idea)
        }
        try openBuiltFeature(project: project, id: feature, files: files, description: description)
    }

    /// Names no new project may take: projects, the dispatcher's businesses with or without a final s, and added businesses.
    private func buildForRealKnownNames() -> Set<String> {
        var names = Set(knownProjects.map { $0.lowercased() })
        // A draft of Add project… left by someone else holds its name: never resumed, so its name is taken.
        if let other = projectDraft?.sheet?.name { names.insert(other.lowercased()) }
        names.formUnion(configData.flatMap { dispatcherBusinesses(config: $0) } ?? [])
        for s in step9ByProject.values { if let a = s.added { names.insert(addedBusinessName(a.business).lowercased()) } }
        for n in names { names.insert(n + "s"); if n.hasSuffix("s") { names.insert(String(n.dropLast())) } }
        return names
    }

    /// The project for `repo`, added through Add project…'s checklist with no sheet on screen and onboarding cards skipped in
    /// the same save that locks it. The draft's id is saved before the lock, and only that draft is resumed; any other draft
    /// blocks (its name was taken when the plan was made). The registered project holding `owner/repo` is used under its current
    /// name, but counts as built only once this flow finished its checklist; until then its checklist is locked and run again.
    /// A saved project name is never trusted (F1, F9, F11).
    private func addBuiltProject(repo: GitHubRepo, purpose: String) async throws -> String {
        let store = FirstRunStore(folder: AppModel.support)
        var progress = loadBuildForRealProgress(store)
        loadProjectDraft()
        guard projectBusy == nil else { throw BuildForRealFailure.busy }
        if let d = projectDraft {
            guard d.id == progress.draft, let name = d.sheet?.name else { throw BuildForRealFailure.busy }
            if let failed = d.steps.first(where: { if case .failed = $0.state { true } else { false } }) {
                await retrySetupStep(failed.id)
            } else {
                await runProjectSetup()
            }
            try finishBuiltProject(name, repo: repo, progress: &progress, store: store)
            return name
        }
        let registered = buildForRealProject(for: repo.fullName, in: projectBook.projects)
        if let registered, progress.added == repo.fullName { return registered }
        let name = registered ?? buildForRealFreeName(idea: repo.name, taken: buildForRealKnownNames())
        guard var sheet = try? addProjectSheet(from: [repo], project: name, existing: existingHere(name: name, folders: []),
                                               owner: repo.owner).sheet else { throw BuildForRealFailure.project }
        sheet.purpose = purpose
        let draftID = UUID().uuidString
        progress.draft = draftID
        do { try saveBuildForRealProgress(progress, store: store) } catch { throw BuildForRealFailure.notSaved }
        guard lockProjectSheet(sheet, onboardingCards: false, draftID: draftID).isEmpty, projectDraft?.id == draftID
        else { throw BuildForRealFailure.project }
        await runProjectSetup()
        try finishBuiltProject(name, repo: repo, progress: &progress, store: store)
        return name
    }

    /// Closes this flow's draft once every step is done or skipped and its onboarding cards are skipped, and records the
    /// repository's project as built.
    private func finishBuiltProject(_ name: String, repo: GitHubRepo, progress: inout BuildForRealProgress, store: FirstRunStore) throws {
        guard let d = projectDraft, buildForRealDraftMatches(d, project: name, repo: repo),
              d.steps.allSatisfy({ if case .done = $0.state { true } else if case .skipped = $0.state { true } else { false } })
        else { throw BuildForRealFailure.project }
        progress.added = repo.fullName
        do { try saveBuildForRealProgress(progress, store: store) } catch { throw BuildForRealFailure.notSaved }
        finishAddProject()
    }

    /// New Feature for the project, with the description and the screens captured at confirmation, in its interview. The feature
    /// whose id an earlier run saved (`progress.feature`) is reopened only while it is that run's, for this project, still at
    /// the start of its interview and with the description and screens just confirmed; otherwise a new one starts with them.
    /// The Create step is never called.
    private func openBuiltFeature(project: String, id: String, files: [FeatureFile], description: String) throws {
        let store = FirstRunStore(folder: AppModel.support)
        var progress = sample ? BuildForRealProgress() : loadBuildForRealProgress(store)
        if let draft = featureDraft(progress.feature),
           buildForRealFeatureReusable(draft, saved: progress.feature, project: project, description: description, files: files) {
            dropBuildForRealScreens(id)
            leaveFirstRunForFeature(draft.id)
            return
        }
        if !sample {
            progress.feature = id
            do { try saveBuildForRealProgress(progress, store: store) } catch { throw BuildForRealFailure.notSaved }
        }
        startFeature(id: id, project: project, description: description, attachments: [], files: files)
        guard featureDraft(id) != nil else { throw BuildForRealFailure.project }
        leaveFirstRunForFeature(id)
    }

    private func leaveFirstRunForFeature(_ id: String) {
        buildForReal18.confirming = false
        closeFirstRun()
        firstRunOpen = false // even after a failed save of the answers: New Feature now holds them
        openFeatureFlow(id)
    }
}
