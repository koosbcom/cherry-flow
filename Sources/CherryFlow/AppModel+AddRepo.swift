import AppKit
import Foundation
import CherryCore

// CF-422: Add repo…, the app side. One project gets one more repo through the per-repo steps of Add project… only, with the
// same approvals (create and push ask). Kept in `repoDraft`, apart from Add project…'s draft, and not saved: a half-done run
// leaves done steps done, and Add repo… again skips what exists.

/// Which run owns `repoBusy`: Cancel starts a new token, so a run still going no longer touches the draft.
@MainActor private var repoRun = UUID()

/// Folders only, several at once (a folder holding several repos lists each).
@MainActor func chooseRepoFolders(_ project: String) -> [URL] {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = false
    panel.allowsMultipleSelection = true
    panel.message = String(localized: "Choose local folders or repos to add to \(project)", table: "AddRepo", bundle: .cherry)
    panel.prompt = String(localized: "Choose", table: "AddRepo", bundle: .cherry)
    return panel.runModal() == .OK ? panel.urls : []
}

extension AppModel {
    // MARK: What the project has

    /// The project's business in config.json, nil when config.json has none for it.
    func configBusiness(_ project: String) -> String? {
        let config = configData.flatMap { dispatcherBusinesses(config: $0) } ?? []
        if let kept = step9(project).business?.lowercased(), config.contains(kept) { return kept }
        return dispatcherBusiness(project: project, businesses: config)
    }

    /// Every repo config.json serves, with or without a business.
    private func configRepoNames() -> Set<String> {
        struct C: Decodable { struct R: Decodable {}; var repos: [String: R]? }
        return Set(configData.flatMap { try? JSONDecoder().decode(C.self, from: $0) }?.repos?.keys.map { $0 } ?? [])
    }

    /// May Add repo… appear in the hover card and context menu for this project (CF-500).
    func canAddRepo(project: String) -> Bool { canAddRepoToProject(project, sample: sample) }

    /// May Add repo… open for this project.
    func addRepoGate(_ project: String, allowUnregistered: Bool = false) -> AddRepoGate {
        CherryCore.addRepoGate(project: project, added: step9(project).added,
                               configBusiness: sample ? nil : configBusiness(project), sample: sample,
                               allowUnregistered: allowUnregistered)
    }

    /// CF-500: plain (non-git) folders linked to this project.
    func projectFolders(_ project: String) -> [String] { projectLinkedFolders(step9(project)) }

    /// CF-500: persists plain (non-git) folders on the project without touching its dispatcher setup.
    func saveLinkedFolders(_ folders: [String], to project: String) {
        let merged = mergedProjectFolders(folders, into: step9(project).folders)
        var settings = projectSettings(project)
        var s9 = settings.step9 ?? ProjectStep9()
        s9.folders = merged.isEmpty ? nil : merged
        settings.step9 = s9
        setProjectSettings(project, settings)
    }

    /// CF-500: opens the legacy folder picker from the project context menu.
    /// Allows unregistered sidebar projects to make their first association while keeping Stop building refused.
    func openAddRepoFromMain(project: String) {
        guard mayOpenRepoDraft(project: project) else { return }
        let folders = chooseRepoFolders(project)
        guard !folders.isEmpty else { return }
        Task {
            await startAddRepo(project: project, folders: folders, host: .main)
            if let problem = repoProblem { say(problem) }
        }
    }

    func openGitHubRepoPicker(project: String, replacing: String? = nil) {
        guard mayOpenRepoDraft(project: project) else { return }
        var draft = RepoDraft(id: UUID().uuidString, project: project, folders: [], created: Date())
        draft.choosingGitHub = true
        draft.replacingGitHubRepo = replacing
        repoDraftHost = .main
        repoDraft = draft
    }

    private func mayOpenRepoDraft(project: String) -> Bool {
        if let refusal = addRepoRefusal(addRepoGate(project, allowUnregistered: true), project: project) {
            say(refusal)
            return false
        }
        guard repoBusy == nil, repoDraft == nil else {
            if let busy = repoBusy {
                say(busy)
            } else if let open = repoDraft {
                say(String(localized: "Finish adding items to \(open.project) first.", table: "AddRepo", bundle: .cherry))
            }
            return false
        }
        return true
    }

    func chooseGitHubRepo(_ repo: GitHubRepo, draft id: String) {
        changeRepoDraft(id) {
            $0.repos = [addRepoRow(github: repo.fullName, baseBranch: repo.defaultBranch)]
            $0.choosingGitHub = false
        }
    }

    func reopenGitHubRepoPicker(draft id: String) {
        changeRepoDraft(id) { $0.choosingGitHub = true }
    }

    /// Settings › Projects › Repos: the repos the plan check counts for the project, with where each comes from.
    func projectRepos(_ project: String) -> [ProjectRepo] {
        let served = sample ? Set(snapshot.tasks.compactMap(\.repo)) : Set(taskRepos)
        let cards = Set(snapshot.tasks.filter { $0.project == project }.compactMap(\.repo))
        let removed = step9(project).removedRepos ?? [:]
        let visible = served.filter { removed[$0.lowercased()] == nil }
        return projectRepoSources(project: project, business: projectBusiness()(project), served: visible,
                                  configRepos: sample ? [:] : configData.map { CherryCore.configRepoBusinesses(config: $0) } ?? [:],
                                  projects: step9ByProject, cardRepos: cards, configServed: sample ? [] : configRepoNames())
    }

    // MARK: Start

    /// Detects the picked folders and opens the sheet with git repos and plain folders. Refused (with `repoProblem`) when the gate is shut.
    func startAddRepo(project: String, folders: [URL], host: AddRepoHost = .settings) async {
        repoProblem = nil
        if let refusal = addRepoRefusal(addRepoGate(project, allowUnregistered: host == .main), project: project) {
            repoProblem = refusal
            return
        }
        guard !folders.isEmpty, repoBusy == nil, repoDraft == nil else { return }
        let token = UUID()
        repoRun = token
        repoDraftHost = host
        repoReadingProject = project
        repoBusy = String(localized: "Reading the folders", table: "AddRepo", bundle: .cherry)
        defer {
            if repoRun == token {
                repoBusy = nil
                repoReadingProject = nil
                if repoDraft == nil { repoDraftHost = nil }
            }
        }
        let paths = folders.map(\.path)
        var draft = RepoDraft(id: UUID().uuidString, project: project, folders: paths, created: Date())
        let runner = setupRunner
        let detected = await Task.detached { paths.map { detectFolder(URL(fileURLWithPath: $0, isDirectory: true), runner: runner) } }.value
        guard repoRun == token, let afterDetect = repoReadingProject else { return }
        let plainFolders = addRepoPlainFolders(detected: detected)
        let hasGit = detected.contains { $0.isGit || $0.children.contains(where: \.isGit) }
        let existing: ExistingProject
        if hasGit {
            existing = await existingHere(name: afterDetect, folders: detected.map(\.folder))
            guard repoRun == token, repoReadingProject != nil else { return }
        } else {
            existing = ExistingProject()
        }
        guard let currentProject = repoReadingProject else { return }
        // New repos go to the owner of the project's vault (named in Settings, else its vault repo's), else of its repos, else
        // the account gh is signed in as.
        let vaultRepoOwner = existing.vaultRepo.flatMap { r -> String? in let parts = r.split(separator: "/"); return parts.count >= 2 ? String(parts[parts.count - 2]) : nil }
        var owner = projectSettings(currentProject).vaultOwner.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            ?? vaultRepoOwner ?? vaultOwner(repos: projectRepos(currentProject).map(\.repo), override: nil)
        var limited = false
        let lacksRemote = detected.flatMap { $0.isGit ? [$0] : $0.children }.contains { $0.isGit && $0.github == nil }
        if lacksRemote, owner == nil {
            owner = await Task.detached { ghLogin(runner: runner) }.value
            guard repoRun == token, repoReadingProject != nil else { return }
        }
        if lacksRemote, let owner {
            limited = await Task.detached { ownerPlanLimited(owner: owner, runner: runner) }.value ?? false
            guard repoRun == token, repoReadingProject != nil else { return }
        }
        guard let finalProject = repoReadingProject else { return }
        draft.project = finalProject
        draft.detected = detected
        draft.existing = existing
        draft.repos = addRepoRows(detected: detected, existing: existing, owner: owner, ownerPlanLimited: limited)
        draft.plainFolders = plainFolders
        repoDraft = draft
    }

    /// He edited a row (GitHub name, base branch, Require CI, Create on GitHub). Only before Add.
    func editRepoRow(_ row: SheetRepo) {
        // Not while GitHub is asked about the rows (Add plans from the rows it asked about).
        guard repoBusy == nil, var d = repoDraft, d.steps.isEmpty, let i = d.repos.firstIndex(where: { $0.rulesKey == row.rulesKey }) else { return }
        d.repos[i] = row
        repoDraft = d
    }

    /// Problems per row (keyed by its GitHub name): what Add project… would refuse for it.
    /// `keeping`: repos this draft itself saved before a Retry, which are not "already one of its repos".
    func repoRowProblems(_ d: RepoDraft, keeping: Set<String> = []) -> [String: [String]] {
        let data = configData
        let config = data.map { CherryCore.configRepoBusinesses(config: $0) } ?? [:]
        let mine = configBusiness(d.project)
        var others: [String: String] = [:]
        for (repo, b) in config where b != mine { others[repo] = b }
        for (name, s) in step9ByProject where !sameName(name, d.project) {
            guard let a = s.added, a.building else { continue }
            for r in a.repos.keys where others[r] == nil { others[r] = name }
        }
        for (r, b) in d.existing.takenRepos where others[r] == nil { others[r] = b }
        let step = step9(d.project)
        let registered = step.added.flatMap { $0.building ? Array($0.repos.keys) : nil } ?? []
        let listed = d.choosingGitHub != nil ? step.githubRepos ?? [] : []
        let saved = Set(keeping.map { $0.lowercased() })
        let own = Set((registered + listed).filter { !saved.contains($0.lowercased()) })
        return addRepoProblems(d.repos, project: d.project, detected: d.detected, otherRepos: others,
                               configRepos: configRepoNames(), configTaken: configTaken(data), ownRepos: own)
    }

    /// Problems per plain folder (keyed by normalized path): already linked to this project.
    func repoFolderProblems(_ d: RepoDraft) -> [String: [String]] {
        guard !d.foldersSaved else { return [:] }
        return addRepoFolderProblems(d.plainFolders, project: d.project, ownFolders: projectFolders(d.project))
    }

    /// Problems that hold back Add for every row: no builder or verifier model to give the new repos.
    var repoPickProblems: [String] { sample ? [] : addedPicksProblems(settings: appSettings, configPicks: configPicks()) }

    /// Live project list for the window hosting Add repo…: sidebar projects for hover/context-menu (including older Done-only
    /// projects while still excluding deleted projects), and `knownProjects` for Settings (CF-500 F6).
    var addRepoKnownProjects: [String] { repoDraftHost == .main ? sidebarProjects : knownProjects }

    // MARK: Add and the checklist

    /// Add: saves plain folders and plans the per-repo steps, running every one that needs no approval. Empty: started; else why not.
    @discardableResult func addRepos() async -> [String] {
        guard let d = repoDraft, d.steps.isEmpty, !d.foldersSaved, repoBusy == nil else { return [] }
        guard !d.repos.isEmpty || !d.plainFolders.isEmpty else { return [] }
        if let missing = addRepoMissingProjectRefusal(d.project, knownProjects: addRepoKnownProjects) {
            return [missing]
        }
        let allowUnregistered = repoDraftHost == .main
        if let refusal = addRepoRefusal(addRepoGate(d.project, allowUnregistered: allowUnregistered), project: d.project) {
            return [refusal]
        }
        let problems = repoRowProblems(d).values.flatMap { $0 }
            + repoFolderProblems(d).values.flatMap { $0 }
            + (d.repos.isEmpty ? [] : repoPickProblems)
        guard problems.isEmpty else { return problems }
        if d.repos.isEmpty {
            saveLinkedFolders(d.plainFolders, to: d.project)
            changeRepoDraft(d.id) { $0.foldersSaved = true }
            return []
        }
        // The branches as he left them on the sheet (rows can't change while repoBusy is set): a branch GitHub confirms it
        // lacks gets the push step; one Git could not ask about (no network) is asked again on the next Add.
        var unpushed: Set<String> = []
        if !sample {
            let token = UUID()
            repoRun = token
            repoBusy = String(localized: "Asking GitHub for the base branches", table: "AddRepo", bundle: .cherry)
            let runner = setupRunner, asked = d.repos
            let withRemote = asked.filter { !$0.createRemote }.map { ($0.github, $0.folder, $0.baseBranch) }
            let answers = await Task.detached { withRemote.map { ($0.0, githubHasBranch(folder: $0.1, repo: $0.0, branch: $0.2, runner: runner)) } }.value
            guard repoRun == token, repoDraft?.id == d.id else { return [] }
            repoBusy = nil
            guard repoDraft?.repos == asked else { return [String(localized: "A repo changed while GitHub was asked. Press Add again.", table: "AddRepo", bundle: .cherry)] }
            let unknown = answers.filter { $0.1 == nil }.map(\.0)
            if !unknown.isEmpty {
                return [String(localized: "GitHub could not be asked whether \(unknown.joined(separator: ", ")) has its base branch. Check the network, then press Add again.", table: "AddRepo", bundle: .cherry)]
            }
            let missingRemote = Set(answers.filter { $0.1 == false }.map(\.0))
            let missingBranches = asked.filter { $0.folder.isEmpty && missingRemote.contains($0.github) }
            if !missingBranches.isEmpty {
                return missingBranches.map { row in
                    String(localized: "GitHub does not have branch \(row.baseBranch) in \(row.github).", table: "ProjectRepos", bundle: .cherry)
                }
            }
            unpushed = missingRemote
        }
        guard let d = repoDraft, d.steps.isEmpty else { return [] }
        if let missing = addRepoMissingProjectRefusal(d.project, knownProjects: addRepoKnownProjects) {
            return [missing]
        }
        let start = addRepoStart(d.repos, project: d.project, added: step9(d.project).added, configBusiness: configBusiness(d.project),
                                 sample: sample, existing: d.existing, detected: d.detected, unpushed: unpushed,
                                 allowUnregistered: allowUnregistered)
        if let refusal = start.refusal { return [refusal] }
        if !d.plainFolders.isEmpty { saveLinkedFolders(d.plainFolders, to: d.project) }
        changeRepoDraft(d.id) {
            if !$0.plainFolders.isEmpty { $0.foldersSaved = true }
            $0.steps = start.steps
        }
        await runRepoSteps()
        return []
    }

    /// His yes to create or push.
    func approveRepoStep(_ id: String) async {
        guard let d = repoDraft, d.steps.first(where: { $0.id == id })?.state == .needsApproval, repoBusy == nil else { return }
        setRepoStep(id, .waiting, draft: d.id)
        await runRepoSteps()
    }

    /// Runs one failed step again.
    func retryRepoStep(_ id: String) async {
        guard let d = repoDraft, case .failed? = d.steps.first(where: { $0.id == id })?.state, repoBusy == nil else { return }
        setRepoStep(id, .waiting, draft: d.id)
        await runRepoSteps()
    }

    /// CF-500 F5: keeps an in-flight Add repo… read or open draft pointing at the renamed project.
    func renameAddRepoProject(from: String, to: String) {
        renameAddRepoTarget(readingProject: &repoReadingProject, draft: &repoDraft, from: from, to: to)
    }

    /// CF-500 F5: closes Add repo… (and cancels any in-flight read) if its target project was deleted.
    func closeAddRepoIfMatching(project: String) {
        if let p = repoReadingProject, sameName(p, project) { closeAddRepo(); return }
        if let d = repoDraft, sameName(d.project, project) { closeAddRepo() }
    }

    /// Closes the sheet. Steps already done stay done (nothing is undone).
    func closeAddRepo() {
        repoRun = UUID()
        repoDraft = nil
        repoDraftHost = nil
        repoReadingProject = nil
        repoBusy = nil
        repoProblem = nil
    }

    private func changeRepoDraft(_ id: String, _ edit: (inout RepoDraft) -> Void) {
        guard var d = repoDraft, d.id == id else { return }
        edit(&d)
        repoDraft = d
    }

    private func setRepoStep(_ step: String, _ state: SetupStepState, draft: String) {
        changeRepoDraft(draft) { d in if let i = d.steps.firstIndex(where: { $0.id == step }) { d.steps[i].state = state } }
    }

    private func repoStepFinished(_ s: SetupStepState) -> Bool {
        switch s { case .done, .skipped: true; default: false }
    }

    /// In order, with Add project…'s runner (`runChecklist`); stops at a step that asks or one that failed.
    private func runRepoSteps() async {
        guard repoBusy == nil, let id = repoDraft?.id else { return }
        let token = UUID()
        repoRun = token
        defer { if repoRun == token { repoBusy = nil } }
        await runChecklist(owns: { repoRun == token && self.repoDraft?.id == id },
                           steps: { self.repoDraft?.steps },
                           set: { self.setRepoStep($0, $1, draft: id) },
                           say: { kind in
                               var shown = ProjectSheet(name: self.repoDraft?.project ?? "", business: "")
                               shown.repos = self.repoDraft?.repos ?? []
                               self.repoBusy = String(localized: "Setting up: \(setupStepTitle(kind, sheet: shown))", table: "AddRepo", bundle: .cherry)
                           },
                           run: { try await self.runRepoStep($0, draft: id) })
    }

    private func runRepoStep(_ kind: SetupStepKind, draft: String) async throws -> String {
        guard let d = repoDraft, d.id == draft else { throw Problem(description: String(localized: "Add repo… was closed", table: "AddRepo", bundle: .cherry)) }
        let runner = setupRunner, token = repoRun
        func row(_ github: String) throws -> SheetRepo {
            guard let r = d.repos.first(where: { $0.github == github }) else { throw Problem(description: String(localized: "\(github) is no longer on the sheet", table: "AddRepo", bundle: .cherry)) }
            return r
        }
        switch kind {
        case .createRemote(let repo):
            let ours = d.createdRepos.contains(repo)
            let line = try await Task.detached { try createPrivateRepo(repo, runner: runner, createdByUs: ours) }.value
            if line == coreText("Created %@ on GitHub, private.", table: "AddProject", repo) { changeRepoDraft(draft) { $0.createdRepos.insert(repo) } }
            return line

        case .push(let repo):
            let r = try row(repo)
            let all = d.detected.flatMap { [$0] + $0.children }
            let check = all.first { $0.folder == r.folder }?.hasPrivacyCheck == true
                || FileManager.default.fileExists(atPath: URL(fileURLWithPath: r.folder).appendingPathComponent("scripts/check-private.sh").path)
            return try await Task.detached { try pushBase(folder: r.folder, repo: repo, branch: r.baseBranch, hasPrivacyCheck: check, runner: runner) }.value

        case .t3Project, .t3Workspace:
            let folder: String
            if case .t3Project(let local) = kind { folder = local } else { folder = try gitHubWorkspace(d.project) }
            guard let t3ctl = t3ctlPath else { throw Problem(description: String(localized: "The dispatcher's t3ctl could not be found. Set it in Settings ▸ Advanced, then Retry.", table: "AddProject", bundle: .cherry)) }
            let t3 = findTool("t3", path: runner.environment?["PATH"], home: FileManager.default.homeDirectoryForCurrentUser)
            let added = d.t3Added.contains(folder)
            let found: (id: String, done: String)
            do { found = try await Task.detached { try addT3Project(folder: folder, t3: t3, t3ctl: t3ctl, runner: runner, alreadyAdded: added) }.value }
            catch let f as SetupFailure {
                if f.afterAdd { changeRepoDraft(draft) { $0.t3Added.insert(folder) } }
                throw f
            }
            let detected = d.detected
            changeRepoDraft(draft) { d in
                d.t3Added.insert(folder)
                // A repo with its own T3 project keeps it.
                for i in d.repos.indices where d.repos[i].t3Project == nil {
                    let local = d.repos[i].folder
                    let inWorkspace = kind == .t3Workspace && local.isEmpty
                    guard inWorkspace || local == folder || (!local.isEmpty && t3Folder(for: local, detected: detected) == folder) else { continue }
                    d.repos[i].t3Project = found.id
                }
            }
            return found.done

        case .dispatcher:
            // Rows with a T3 project from the plan (skipped step) keep it; the others got theirs from the T3 step.
            var rows = d.repos
            for i in rows.indices where rows[i].t3Project == nil && !rows[i].folder.isEmpty {
                rows[i].t3Project = d.existing.t3Projects[rows[i].folder] ?? d.existing.t3Projects[t3Folder(for: rows[i].folder, detected: d.detected)]
            }
            let missing = rows.filter { $0.t3Project == nil }.map(\.github)
            if !missing.isEmpty { throw Problem(description: String(localized: "T3 has no project for \(missing.joined(separator: ", ")) yet: finish its T3 step first.", table: "AddProject", bundle: .cherry)) }
            // Every branch must be on GitHub: a push that failed, or a draft closed before it, must not register the repo. Asked
            // first, since it waits on the network; everything after it runs without waiting, on the state as it is then.
            let check = rows.map { ($0.github, $0.folder, $0.baseBranch) }
            let notPushed = await Task.detached { check.filter { githubHasBranch(folder: $0.1, repo: $0.0, branch: $0.2, runner: runner) != true }.map { "\($0.0) (\($0.2))" } }.value
            // Closed (or closed and opened again) while Git answered: this run no longer writes anything.
            guard repoRun == token, let current = repoDraft, current.id == draft else { throw Problem(description: String(localized: "Add repo… was closed", table: "AddRepo", bundle: .cherry)) }
            if let missing = addRepoMissingProjectRefusal(current.project, knownProjects: addRepoKnownProjects) {
                throw Problem(description: missing)
            }
            if !notPushed.isEmpty {
                throw Problem(description: String(localized: "GitHub does not show the base branch of \(notPushed.joined(separator: ", ")) yet, so nothing was registered. Push it, then Retry.", table: "AddRepo", bundle: .cherry))
            }
            var s = step9(current.project)
            guard s.added?.building != false else { throw Problem(description: addRepoRefusal(.stopped, project: current.project) ?? "") }
            // Ownership again, read now, right before the merge: config.json or another project may have taken a repo meanwhile.
            // Repos this draft saved before a Retry (same folder) are not a clash.
            let saved = Set(rows.filter { r in
                s.added?.repos[r.github]?.localPath == r.folder && (!r.folder.isEmpty || current.githubEditSaved == true)
            }.map(\.github))
            let now = repoRowProblems(current, keeping: saved).values.flatMap { $0 }
            if !now.isEmpty { throw Problem(description: now.joined(separator: " ")) }
            let picks = configPicks(), data = configData
            let pickProblems = addedPicksProblems(settings: appSettings, configPicks: picks)
            if !pickProblems.isEmpty { throw Problem(description: pickProblems.joined(separator: " ")) }
            let business = s.added?.business ?? configBusiness(current.project) ?? addedBusinessName(current.project)
            // Merged into what the project has, never replacing it: its earlier repos, business and WIP stay.
            let merged = addedWithNewRepos(rows, into: s.added, business: business, wip: s.wip ?? 2, existing: current.existing, settings: appSettings, configPicks: picks)
            // The kit's checks for the new repos only: an earlier entry config.json now serves stays, and blocks nothing.
            var fresh = merged
            fresh.repos = merged.repos.filter { k, _ in rows.contains { $0.github == k } }
            let kit = CherryCore.addedProblems(fresh, project: current.project, projects: step9ByProject,
                                               configBusinesses: data.flatMap { dispatcherBusinesses(config: $0) } ?? [],
                                               configRepos: configRepoNames(), configTaken: configTaken(data))
            if !kit.isEmpty { throw Problem(description: kit.joined(separator: " ")) }
            s.added = merged
            if current.choosingGitHub != nil {
                if current.githubEditSaved != true {
                    try registerGitHubRepo(rows, draft: current, step: &s)
                    changeRepoDraft(draft) { $0.githubEditSaved = true }
                }
            } else {
                let refused = setStep9(current.project, s)
                if !refused.isEmpty { throw Problem(description: refused.joined(separator: " ")) }
            }
            // CF-471: with the project's auto-merge rule on, the new repos start with auto-merge on.
            let ruleRefused = autoMergeRuleForAddedRepos(project: current.project, repos: rows.map(\.github))
            if !ruleRefused.isEmpty { throw Problem(description: ruleRefused.joined(separator: " ")) }
            readServedRepos()
            let list = rows.map(\.github).sorted().joined(separator: ", ")
            let counted = Set(featureRepos(current.project))
            let notCounted = rows.map(\.github).filter { !counted.contains($0) }
            if !notCounted.isEmpty {
                throw Problem(description: String(localized: "\(notCounted.joined(separator: ", ")) was saved, but the dispatcher would not take it. Check Settings ▸ Models, then Retry.", table: "AddRepo", bundle: .cherry))
            }
            let gets = String(localized: "The dispatcher takes \(merged.business) cards for \(list) too.", table: "AddRepo", bundle: .cherry)
            return overridesApplied ? gets : String(localized: "\(gets) The dispatcher takes them once its step 9 and 10 kits are applied.", table: "AddProject", bundle: .cherry)

        case .onboardingCards:
            let pending = Set(d.steps.compactMap { s -> String? in
                switch s.kind { case .createRemote(let r), .push(let r): repoStepFinished(s.state) ? nil : r; default: nil }
            })
            var sheet = ProjectSheet(name: d.project, business: addedBusinessName(d.project))
            // Only repos now registered for this project, from this folder, get cards.
            let registered = step9(d.project).added.flatMap { $0.building ? $0.repos : nil } ?? [:]
            sheet.repos = d.repos.filter { registered[$0.github]?.localPath == $0.folder }
            let cards = onboardingCards(sheet, detected: d.detected, ready: Set(d.repos.map(\.github)).subtracting(pending))
            return try await createOnboardingCards(cards)

        case .settings, .vault, .starterNote:
            // Never planned by Add repo…: these belong to the project.
            return String(localized: "Left as it is.", table: "AddRepo", bundle: .cherry)
        }
    }

    private func registerGitHubRepo(_ rows: [SheetRepo], draft: RepoDraft, step: inout ProjectStep9) throws {
        guard let repo = rows.first?.github else { return }
        if let old = draft.replacingGitHubRepo {
            try step.replaceGitHubRepo(old: old, new: repo)
            try prepareGitHubRepoRemoval(old, project: draft.project, step: &step)
        } else {
            try step.addGitHubRepo(repo)
        }
        step.removedRepos?.removeValue(forKey: repo.lowercased())
        if step.removedRepos?.isEmpty == true { step.removedRepos = nil }
        var projects = step9ByProject
        projects[draft.project] = step
        let problems = modelSettingsProblems(appSettings, projects: projects, known: modelIDs, businessOf: projectBusiness(), configPicks: configPicks())
        guard problems.isEmpty else { throw Problem(description: problems.joined(separator: " ")) }
        try saveGitHubRepoEdit(step, project: draft.project)
    }
}
