import Foundation
import CherryCore

// Step 10: Add project…, the app side (part 2). The UI (part 5) calls these. One draft at a time, saved in project-drafts.json so a
// half-done setup survives a restart. Detection is part 1's, the interviewer's prompts part 3's; this file runs them and the checklist.

/// The running interview, so Cancel and Lock can stop it.
@MainActor private var projectWork: Task<Void, Never>?
@MainActor private var projectDraftRead = false
/// What `retryProjectStep` runs again: the detection or interviewer turn that failed before Lock.
@MainActor private var projectRetry: (() -> Void)?
/// Which run owns `projectBusy`: a run clears or changes it only while it still owns it (Cancel starts a new token).
@MainActor private var projectRun = UUID()

extension AppModel {
    private var projectDraftsFile: URL { AppModel.support.appendingPathComponent("project-drafts.json") }
    var configData: Data? { try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")) }

    // MARK: Busy

    /// Takes `projectBusy` for one run, synchronously. Nil when something else is running.
    private func claimProject(_ text: String) -> UUID? {
        guard projectBusy == nil else { return nil }
        let token = UUID()
        projectRun = token
        projectBusy = text
        return token
    }
    private func projectSays(_ text: String, _ token: UUID) { if projectRun == token { projectBusy = text } }
    private func releaseProject(_ token: UUID) { if projectRun == token { projectBusy = nil } }
    private func owns(_ token: UUID) -> Bool { projectRun == token }

    // MARK: The draft file

    /// Reads project-drafts.json once (the UI calls this when it opens; `startAddProject` too).
    func loadProjectDraft() {
        guard !projectDraftRead else { return }
        projectDraftRead = true
        guard !sample, projectDraft == nil, let data = try? Data(contentsOf: projectDraftsFile) else { return }
        if let saved = try? JSONDecoder().decode([ProjectDraft].self, from: data) {
            // A step that was running when the app quit runs again. Changed on a copy: writing `projectDraft?.steps` from an
            // expression that reads `projectDraft` is an exclusivity conflict on the observed property (crashed at open).
            guard var d = saved.last else { return }
            d.steps = d.steps.map { var s = $0; if s.state == .running { s.state = .waiting }; return s }
            projectDraft = d
        } else { _ = keptAside(projectDraftsFile) }
    }

    private func saveProjectDraft() {
        guard !sample else { return }
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        if let d = projectDraft { try? JSONEncoder().encode([d]).write(to: projectDraftsFile, options: .atomic) }
        else { try? FileManager.default.removeItem(at: projectDraftsFile) }
    }

    private func changeProjectDraft(_ edit: (inout ProjectDraft) -> Void) {
        guard var d = projectDraft else { return }
        edit(&d)
        projectDraft = d
        saveProjectDraft()
    }

    /// Sets one step's state by its id, in whatever draft is there now (never an index taken before an await).
    private func setStep(_ id: String, _ state: SetupStepState, draft: String) {
        guard projectDraft?.id == draft else { return }
        changeProjectDraft { d in if let i = d.steps.firstIndex(where: { $0.id == id }) { d.steps[i].state = state } }
    }

    /// GUI apps get a short PATH: git, gh, t3 and node live in Homebrew's folders, ~/.local/bin or the dispatcher's node folder.
    var setupRunner: ProcessRunner {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        let node = Node.find(dispatcher: folder)?.path
        env["PATH"] = ([node, "/opt/homebrew/bin", "/usr/local/bin", home, env["PATH"] ?? "/usr/bin:/bin"] as [String?]).compactMap { $0 }.joined(separator: ":")
        return ProcessRunner(environment: env)
    }

    var t3ctlPath: String? { appSettings.upkeep.t3ctlPath.flatMap { $0.isEmpty ? nil : $0 } ?? helper?.t3ctl }

    /// Repos (and their business) config.json serves, for the sheet's clash checks.
    private func configRepoBusinesses() -> [String: String] {
        struct C: Decodable { struct R: Decodable { var business: String? }; var repos: [String: R]? }
        guard let data = configData, let c = try? JSONDecoder().decode(C.self, from: data) else { return [:] }
        return (c.repos ?? [:]).mapValues { $0.business ?? String(localized: "the dispatcher", table: "AddProject", bundle: .cherry) }
    }

    /// True when a locked draft still has steps to finish.
    private var unfinishedSetup: Bool { projectDraft.map { $0.locked && !$0.steps.allSatisfy { isFinished($0.state) } } ?? false }

    // MARK: Start and interview

    /// Drafts a sheet from the selected GitHub repos and starts the interview.
    /// Refused while a locked checklist is unfinished: he resumes or cancels it first.
    func startAddProject(name: String, repos: [GitHubRepo]) async {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = knownProjects.first { sameName($0, typed) } ?? typed
        guard let token = claimProject(String(localized: "Preparing the project sheet", table: "GitHubRepos", bundle: .cherry)) else { return }
        loadProjectDraft()
        if unfinishedSetup, let d = projectDraft {
            projectProblem = d.sheet.map { String(localized: "Add project… for \($0.name) is not finished. Resume its checklist, or cancel it, before starting another.", table: "AddProject", bundle: .cherry) }
                ?? String(localized: "Add project… for another project is not finished. Resume its checklist, or cancel it, before starting another.", table: "AddProject", bundle: .cherry)
            addingProject = true
            releaseProject(token)
            return
        }
        projectWork?.cancel()
        projectProblem = nil; projectRetry = nil; projectWarnings = []
        addingProject = true
        var existing = sample ? ExistingProject() : await existingHere(name: name, folders: [])
        guard owns(token) else { return }
        if !sample {
            let added = step9(name).added.flatMap { $0.building ? $0 : nil }
            existing.repos = CherryCore.projectRepos(project: name, added: added, configRepos: configRepoBusinesses(), businessOf: projectBusiness())
        }
        do {
            let prepared = try addProjectSheet(from: repos, project: name, existing: existing, owner: projectBook.projects[name]?.vaultOwner)
            var draft = ProjectDraft(id: UUID().uuidString, folders: [], created: Date())
            draft.sheet = prepared.sheet
            draft.steps = prepared.steps
            let language = OutputLanguage.app
            draft.language = language
            projectStartForm = ("", [])
            projectDraft = draft
            saveProjectDraft()
            projectSays(String(localized: "The interviewer is drafting the project sheet", table: "GitHubRepos", bundle: .cherry), token)
            let prompt = projectInterviewPrompt(sheet: prepared.sheet, detected: [], language: language)
            projectWork = Task { await interview(first: prompt, token: token) }
        } catch {
            projectProblem = error.localizedDescription
            releaseProject(token)
        }
    }

    /// The interviewer's current question, nil while it thinks or once it proposes the sheet. Questions are kept in the draft's
    /// `asked` as JSON, so the shown question survives a restart.
    var projectQuestion: ProjectQuestion? {
        guard let d = projectDraft, projectBusy == nil, !d.locked, d.asked.count > d.answers.count, let last = d.asked.last else { return nil }
        return (try? JSONDecoder().decode(ProjectQuestion.self, from: Data(last.utf8))) ?? ProjectQuestion(question: last)
    }

    /// His answer to the current question.
    func answerProjectQuestion(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, projectQuestion != nil, let sheet = projectDraft?.sheet, let token = claimProject(String(localized: "The interviewer is thinking", table: "AddProject", bundle: .cherry)) else { return }
        projectProblem = nil
        changeProjectDraft { $0.answers.append(text) }
        let prompt = projectInterviewTurnPrompt(answer: text, sheet: sheet, asked: projectDraft?.asked.count ?? 0, language: projectDraft?.language ?? .en)
        projectWork = Task { await interview(next: prompt, token: token) }
    }

    /// He edited the sheet: saved, and the fields he changed are his (the interviewer's proposal leaves them alone).
    /// Name and business stay as started (the UI does not offer them).
    func editProjectSheet(_ new: ProjectSheet) {
        guard let old = projectDraft?.sheet, projectDraft?.locked == false else { return }
        var s = new
        s.name = old.name; s.business = old.business
        if s.vaultOwner != old.vaultOwner { s = sheetWithOwner(s, from: old.vaultOwner) } // new repos follow the owner
        changeProjectDraft { d in
            if s.purpose != old.purpose { d.edited.insert("purpose") }
            if s.risk != old.risk { d.edited.insert("risk") }
            if s.stages != old.stages { d.edited.insert("stages") }
            if s.devName != old.devName { d.edited.insert("devName") }
            if s.prodName != old.prodName { d.edited.insert("prodName") }
            if s.devURL != old.devURL { d.edited.insert("devURL") }
            if s.prodURL != old.prodURL { d.edited.insert("prodURL") }
            if s.wip != old.wip { d.edited.insert("wip") }
            if s.vaultOwner != old.vaultOwner { d.edited.insert("vaultOwner") }
            for r in s.repos {
                let before = old.repos.first { $0.rulesKey == r.rulesKey }
                if r.repoRules != before?.repoRules { d.edited.insert("repos.\(r.rulesKey).repoRules") }
                if r.verifierRules != before?.verifierRules { d.edited.insert("repos.\(r.rulesKey).verifierRules") }
            }
            d.sheet = s
        }
        // The interviewer's Check notes stay until he locks; the rule warnings follow his edits.
        projectWarnings = projectWarnings.filter { $0.hasPrefix("Check: ") } + s.repos.flatMap { ruleWarnings($0.repoRules + "\n" + $0.verifierRules) }
    }

    /// True when `retryProjectStep` has something to try again (the UI shows Try again only then).
    var canRetryProjectStep: Bool { projectRetry != nil }

    /// Projects whose added business is still building: listed in the sidebar and New Feature… even before their first card.
    var addedOnlyProjects: [String] {
        step9ByProject.filter { $0.value.added?.building == true }.keys.filter { k in !snapshot.projects.contains { sameName($0, k) } }.sorted()
    }
    var projectsWithAdded: [String] { snapshot.projects + addedOnlyProjects }

    /// The repos a project's added business builds (none after Stop building).
    func addedRepoNames(_ project: String) -> Set<String> {
        Set(step9ByProject.first { sameName($0.key, project) }?.value.added.flatMap { $0.building ? Array($0.repos.keys) : nil } ?? [])
    }

    /// Tries again what failed before Lock: the detection or the interviewer's last turn.
    func retryProjectStep() {
        guard projectBusy == nil, let again = projectRetry else { return }
        projectRetry = nil
        projectProblem = nil
        again()
    }

    /// Closes Add project… once every step is done or skipped. Not a cancellation: the draft is simply finished.
    func finishAddProject() {
        guard let d = projectDraft, d.locked, projectBusy == nil, d.steps.allSatisfy({ isFinished($0.state) }) else { return }
        projectDraft = nil
        projectProblem = nil; projectRetry = nil; projectWarnings = []
        addingProject = false
        saveProjectDraft()
    }

    /// Starts the interviewer's thread (`first`) or sends the next turn (`next`), reads the reply (one fix request if it can't be
    /// read) and shows the question or fills the sheet. `token` owns `projectBusy`.
    private func interview(first: String? = nil, next: String? = nil, token: UUID) async {
        let draftID = projectDraft?.id
        do {
            let turn: ProjectInterviewTurn
            if sample {
                try await Task.sleep(for: .seconds(1.2))
                turn = (projectDraft?.answers.isEmpty ?? true)
                    ? .ask(ProjectQuestion(question: String(localized: "What is this project for, in one sentence?", table: "AddProject", bundle: .cherry), why: String(localized: "The sample interviewer asks one question.", table: "AddProject", bundle: .cherry),
                                           options: [String(localized: "A shop", table: "AddProject", bundle: .cherry), String(localized: "An internal tool", table: "AddProject", bundle: .cherry)]))
                    : .propose(purpose: projectDraft?.answers.last ?? "", risk: String(localized: "Sample: nothing real.", table: "AddProject", bundle: .cherry), rules: [:], stages: [.prod], devName: nil, prodName: "production")
            } else {
                turn = try await interviewTurn(first: first, next: next)
            }
            try Task.checkCancellation()
            guard owns(token), projectDraft?.id == draftID else { return }
            switch turn {
            case .ask(let q):
                let shown = (try? JSONEncoder().encode(q)).map { String(decoding: $0, as: UTF8.self) } ?? q.question
                changeProjectDraft { if !$0.locked { $0.asked.append(shown) } }
            case .propose(let purpose, let risk, let rules, let stages, let devName, let prodName, let checks):
                changeProjectDraft { d in
                    // After Lock the sheet is his; before, only fields he has not edited take the proposal.
                    guard !d.locked, var s = d.sheet else { return }
                    let mine = d.edited
                    if !mine.contains("purpose") { s.purpose = purpose }
                    if !mine.contains("risk") { s.risk = risk }
                    if !mine.contains("stages"), !stages.isEmpty { s.stages = stages }
                    if !mine.contains("devName"), let devName { s.devName = devName }
                    if !mine.contains("prodName"), let prodName { s.prodName = prodName }
                    for i in s.repos.indices {
                        guard let r = rules[s.repos[i].github] else { continue }
                        let f = s.repos[i].rulesKey
                        if !mine.contains("repos.\(f).repoRules"), let repoRules = r.first { s.repos[i].repoRules = repoRules }
                        if !mine.contains("repos.\(f).verifierRules"), r.count > 1 { s.repos[i].verifierRules = r[1] }
                    }
                    d.sheet = s
                }
                projectWarnings = checks.map { "Check: " + $0 } + (projectDraft?.sheet?.repos ?? []).flatMap { ruleWarnings($0.repoRules + "\n" + $0.verifierRules) }
                if let t = projectDraft?.thread, !sample { settleHelper(t) }
            }
            releaseProject(token)
        } catch is CancellationError {
        } catch {
            guard owns(token) else { return }
            releaseProject(token)
            // He can try the same turn again, or fill the sheet himself and lock it.
            projectProblem = String(localized: "The interviewer stopped: \(String(describing: error))", table: "AddProject", bundle: .cherry)
            projectRetry = { [weak self] in
                guard let self, let again = self.claimProject(String(localized: "The interviewer is thinking", table: "AddProject", bundle: .cherry)) else { return }
                projectWork = Task { await self.interview(first: first, next: next, token: again) }
            }
        }
    }

    /// While T3 waits for a person in the interviewer's thread, the busy line says so (and where to answer).
    private func waitingNote(_ what: String?) {
        guard projectBusy != nil else { return }
        // Helper.swift names what T3 waits for in English ("an answer", "an approval"); shown in his language.
        let waitsFor = what.map { $0 == "an answer" ? String(localized: "an answer", table: "AddProject", bundle: .cherry) : $0 == "an approval" ? String(localized: "an approval", table: "AddProject", bundle: .cherry) : $0 }
        projectBusy = waitsFor.map { String(localized: "T3 is waiting for \($0) in the interviewer's thread: answer it in T3 (\"Cherry Flow add project … interviewer\")", table: "AddProject", bundle: .cherry) }
            ?? String(localized: "The interviewer is thinking", table: "AddProject", bundle: .cherry)
    }

    private func interviewTurn(first: String?, next: String?) async throws -> ProjectInterviewTurn {
        guard let helper else { throw Problem(description: String(localized: "The dispatcher's settings could not be read", table: "AddProject", bundle: .cherry)) }
        guard let node = Node.find(dispatcher: folder) else { throw Problem(description: String(localized: "The node command was not found", table: "AddProject", bundle: .cherry)) }
        // An existing T3 project runs the interviewer (read-only, given the new folders' paths): the new one may not exist yet.
        guard let repo = taskRepos.first(where: { helper.repos[$0] != nil }), let host = helper.repos[repo] else {
            throw Problem(description: String(localized: "The dispatcher has no T3 project to run the interviewer in", table: "AddProject", bundle: .cherry))
        }
        let name = projectDraft?.sheet?.name ?? "project"
        let repos = projectDraft?.sheet?.repos.map(\.github) ?? []
        var thread = projectDraft?.thread, turn = 1
        if let next, let t = thread {
            turn = ((await readTalk(t))?.turns.count ?? 0) + 1
            _ = try await node.run(prompt: next) { helperSend(helper, thread: t, promptFile: $0) }
        } else {
            let said = try await withAppPick(.interviewer, repo: repo, project: name) { pick in
                try await node.run(prompt: first ?? "") { [helper.t3ctl, "new", "--project", host.project, "--title", "Cherry Flow add project \(name) interviewer"]
                    + (pick.map { modelArguments($0) } ?? ["--provider", "claudeAgent", "--model", "claude-opus-5-5"]) + ["--prompt-file", $0] }
            }
            guard let t = startedThread(said) else { throw Problem(description: String(localized: "T3 did not name the new thread", table: "AddProject", bundle: .cherry)) }
            changeProjectDraft { $0.thread = t }
            thread = t
        }
        guard let thread else { throw Problem(description: String(localized: "The interviewer has no thread", table: "AddProject", bundle: .cherry)) }
        let reply = try await featureAnswer(in: thread, turn: turn, waiting: waitingNote)
        if let parsed = parseProjectTurn(reply, repos: repos) { return parsed }
        let problem = projectTurnProblem(reply, repos: repos) ?? "the reply could not be read"
        let fixTurn = ((await readTalk(thread))?.turns.count ?? turn) + 1
        _ = try await node.run(prompt: projectTurnFix(problem)) { helperSend(helper, thread: thread, promptFile: $0) }
        let again = try await featureAnswer(in: thread, turn: fixTurn, waiting: waitingNote)
        guard let parsed = parseProjectTurn(again, repos: repos) else {
            let why = projectTurnProblem(again, repos: repos) ?? problem
            // `why` is the parser's English note, also sent to the interviewer as the fix request: shown only in English.
            throw Problem(description: AppLanguage.current == .en ? String(localized: "The interviewer answered twice in a way Cherry Flow could not read (\(why))", table: "AddProject", bundle: .cherry)
                          : String(localized: "The interviewer answered twice in a way Cherry Flow could not read.", table: "AddProject", bundle: .cherry))
        }
        return parsed
    }

    // MARK: Lock and checklist

    /// What would make the dispatcher kit drop this sheet's business or repos: WIP 1…5, a T3 project or folder config.json's repos
    /// use, a business config.json or another added project has (names normalised, with or without a final s), a repo config.json has
    /// in any case. Repos config.json already serves are left out (upgrade in place). T3 projects still to be made are not checked here.
    func addedProblems(sheet: ProjectSheet, configData: Data?) -> [String] {
        let own = Set(configRepoBusinesses().keys.map { $0.lowercased() })
        var added = mergedAdded(dispatcherRegistration(sheet, picks: configPicks()), into: step9(sheet.name).added)
        added.repos = added.repos.filter { !own.contains($0.key.lowercased()) }
        for (k, r) in added.repos where r.t3Project.isEmpty { added.repos[k]?.t3Project = "to be made in T3" }
        return CherryCore.addedProblems(added, project: sheet.name, projects: step9ByProject,
                                        configBusinesses: configData.flatMap { dispatcherBusinesses(config: $0) } ?? [],
                                        configRepos: Set(configRepoBusinesses().keys), configTaken: configTaken(configData))
    }

    private func dispatcherRegistration(_ sheet: ProjectSheet, picks: [String: [String: ModelPick]]) -> AddedProject {
        var registration = addedProject(from: sheet, settings: appSettings, configPicks: picks)
        if sheet.usesGitHubWorkspace {
            // Existing registrations may still point to local repos. Only add the new ones.
            let registered = Set(sheet.existing.repos.map { $0.lowercased() })
            registration.repos = registration.repos.filter { !registered.contains($0.key.lowercased()) }
        }
        return registration
    }

    /// Problems that block locking. Empty: locked, and the checklist is planned. Warnings about loosened rules go to `projectWarnings`.
    func lockProjectSheet(_ sheet: ProjectSheet) -> [String] {
        guard projectBusy == nil else { return [String(localized: "Cherry Flow is still busy (\(projectBusy ?? "")). Lock when it is done.", table: "AddProject", bundle: .cherry)] }
        guard projectDraft?.locked != true else { return [String(localized: "This sheet is already locked.", table: "AddProject", bundle: .cherry)] }
        let data = configData
        var businesses = data.flatMap { dispatcherBusinesses(config: $0) } ?? []
        var repos = configRepoBusinesses()
        for (name, s) in step9ByProject where name != sheet.name {
            guard let a = s.added, a.building else { continue }
            businesses.insert(addedBusinessName(a.business))
            for r in a.repos.keys where repos[r] == nil { repos[r] = name }
        }
        // Upgrade in place: what this project already has is not a clash.
        if let own = sheet.existing.business { businesses.remove(addedBusinessName(own)); businesses.remove(own.lowercased()) }
        for r in sheet.existing.repos { repos[r] = nil }
        let detected = projectDraft?.detected ?? []
        // A repo inside a folder holding several uses that folder's T3 project, when T3 already has it.
        var sheet = sheet
        for i in sheet.repos.indices where !sheet.usesGitHubWorkspace && sheet.repos[i].t3Project == nil {
            sheet.repos[i].t3Project = sheet.existing.t3Projects[t3Folder(for: sheet.repos[i].folder, detected: detected)] ?? sheet.existing.t3Projects[sheet.repos[i].folder]
        }
        let secrets = sheet.repos.flatMap { ruleSecrets($0.repoRules + "\n" + $0.verifierRules) }
            .map { String(localized: "The rules for agents hold what looks like a secret (\($0)). Take it out: rules go to the dispatcher and the vault.", table: "AddProject", bundle: .cherry) }
        var problems = sheetProblems(sheet, otherBusinesses: businesses, otherRepos: repos, detected: detected) + secrets
        if !sample { problems += addedPicksProblems(settings: appSettings, configPicks: configPicks()) + addedProblems(sheet: sheet, configData: data) }
        projectWarnings = sheet.repos.flatMap { ruleWarnings($0.repoRules + "\n" + $0.verifierRules) }
        guard problems.isEmpty else { return problems }
        projectWork?.cancel(); projectWork = nil
        if projectDraft == nil { projectDraft = ProjectDraft(id: UUID().uuidString, folders: sheet.repos.map(\.folder), created: Date()) }
        changeProjectDraft { d in d.sheet = sheet; d.locked = true; d.steps = setupPlan(sheet, detected: detected) }
        if let t = projectDraft?.thread, !sample { settleHelper(t) }
        return []
    }

    /// Runs every waiting step it may run without asking; stops at a step that needs his approval, or one that failed.
    func runProjectSetup() async {
        guard let token = claimProject(String(localized: "Setting up", table: "AddProject", bundle: .cherry)) else { return } // one run at a time
        await runSteps(token)
    }

    /// The checklist, in order, with `projectBusy` held by `token`; clears it at the end if this run still owns it.
    private func runSteps(_ token: UUID) async {
        defer { releaseProject(token) }
        guard let id = projectDraft?.id else { return }
        await runChecklist(owns: { self.owns(token) && self.projectDraft?.id == id && self.projectDraft?.locked == true },
                           steps: { self.projectDraft?.steps },
                           set: { self.setStep($0, $1, draft: id) },
                           say: { self.projectSays(String(localized: "Setting up: \(self.stepTitle($0))", table: "AddProject", bundle: .cherry), token) },
                           run: { try await self.run($0, draft: id, token: token) })
    }

    /// The setup checklist's runner, shared by Add project… and Add repo… (each with its own draft): runs the waiting steps in
    /// order and stops at one that needs his approval or failed. `owns` false (cancelled, closed, another draft) stops it and
    /// keeps the step's result out of the draft.
    func runChecklist(owns: () -> Bool, steps: () -> [SetupStep]?, set: (String, SetupStepState) -> Void, say: (SetupStepKind) -> Void,
                      run: (SetupStepKind) async throws -> String) async {
        while owns(), let step = steps()?.first(where: { !isFinished($0.state) }) {
            guard step.state == .waiting else { break } // needs his approval, or failed: he decides
            set(step.id, .running)
            say(step.kind)
            let state: SetupStepState
            if sample {
                try? await Task.sleep(for: .seconds(0.6))
                state = .done(String(localized: "Sample: nothing was written.", table: "AddProject", bundle: .cherry))
            } else {
                do { state = .done(try await run(step.kind)) } catch { state = .failed("\(error)") }
            }
            guard owns() else { break } // cancelled meanwhile
            set(step.id, state)
        }
    }

    private func isFinished(_ s: SetupStepState) -> Bool {
        switch s { case .done, .skipped: true; default: false }
    }

    private func stepTitle(_ k: SetupStepKind) -> String {
        switch k {
        case .settings: String(localized: "project settings", table: "AddProject", bundle: .cherry)
        case .vault: String(localized: "the vault", table: "AddProject", bundle: .cherry)
        case .createRemote(let r): String(localized: "creating \(r)", table: "AddProject", bundle: .cherry)
        case .push(let r): String(localized: "pushing to \(r)", table: "AddProject", bundle: .cherry)
        case .t3Workspace: String(localized: "the T3 workspace", table: "GitHubRepos", bundle: .cherry)
        case .t3Project(let f): String(localized: "the T3 project for \(URL(fileURLWithPath: f).lastPathComponent)", table: "AddProject", bundle: .cherry)
        case .dispatcher: String(localized: "the dispatcher", table: "AddProject", bundle: .cherry)
        case .onboardingCards: String(localized: "onboarding cards", table: "AddProject", bundle: .cherry)
        case .starterNote: String(localized: "the starter note", table: "AddProject", bundle: .cherry)
        }
    }

    /// His yes to a step that asks (create a GitHub repo, the first push).
    func approveSetupStep(_ id: String) async {
        guard let d = projectDraft, d.steps.first(where: { $0.id == id })?.state == .needsApproval, let token = claimProject(String(localized: "Setting up", table: "AddProject", bundle: .cherry)) else { return }
        setStep(id, .waiting, draft: d.id)
        await runSteps(token)
    }

    /// Runs one failed step again.
    func retrySetupStep(_ id: String) async {
        guard let d = projectDraft, case .failed? = d.steps.first(where: { $0.id == id })?.state, let token = claimProject(String(localized: "Setting up", table: "AddProject", bundle: .cherry)) else { return }
        setStep(id, .waiting, draft: d.id)
        await runSteps(token)
    }

    /// Drops the draft. Steps already done stay done (nothing is undone).
    func cancelAddProject() {
        projectWork?.cancel(); projectWork = nil
        projectRun = UUID() // whatever still runs no longer owns projectBusy
        if let t = projectDraft?.thread, !sample, projectDraft?.locked == false { settleHelper(t) }
        projectDraft = nil
        projectBusy = nil
        projectProblem = nil; projectRetry = nil; projectWarnings = []
        addingProject = false
        saveProjectDraft()
    }

    /// Settings ▸ Projects: the project's added business and repos leave the overrides file; cards, vault and repos stay.
    /// Never refused: stopping must not wait on an unrelated Settings problem.
    func stopBuilding(_ project: String) {
        guard !sample else { return }
        var s = projectSettings(project)
        guard var step9 = s.step9, step9.added?.building == true else { return }
        step9.added?.building = false
        s.step9 = step9
        setProjectSettings(project, s)
        writeOverrides()
        readServedRepos()
    }

    // MARK: The steps

    private func sheetRepo(_ github: String) throws -> SheetRepo {
        guard let r = projectDraft?.sheet?.repos.first(where: { $0.github == github }) else { throw Problem(description: String(localized: "\(github) is no longer on the sheet", table: "AddProject", bundle: .cherry)) }
        return r
    }

    private func detectedRepo(_ folder: String) -> DetectedRepo? {
        let all = (projectDraft?.detected ?? []).flatMap { [$0] + $0.children }
        return all.first { $0.folder == folder }
    }

    private func run(_ kind: SetupStepKind, draft: String, token: UUID) async throws -> String {
        guard let d = projectDraft, d.id == draft, let sheet = d.sheet else { throw Problem(description: String(localized: "The sheet is gone", table: "AddProject", bundle: .cherry)) }
        let name = sheet.name, runner = setupRunner
        switch kind {
        case .settings:
            var s = projectBook.projects[name] ?? ProjectSettings(stages: sheet.stages)
            s.stages = sheet.stages
            s.devName = sheet.devName ?? s.devName; s.devURL = sheet.devURL ?? s.devURL
            s.prodName = sheet.prodName ?? s.prodName; s.prodURL = sheet.prodURL ?? s.prodURL
            s.vaultOwner = sheet.vaultOwner ?? s.vaultOwner
            var step9 = s.step9 ?? ProjectStep9()
            if step9.business == nil { step9.business = sheet.existing.business ?? addedBusinessName(sheet.business) }
            if sheet.usesGitHubWorkspace {
                step9.githubRepos = githubReposToSave(from: sheet, keeping: step9.githubRepos ?? sheet.existing.repos)
            }
            s.step9 = step9
            setProjectSettings(name, s)
            if sheet.usesGitHubWorkspace {
                return String(localized: "Saved \(name)'s settings and GitHub repositories.", table: "GitHubRepos", bundle: .cherry)
            }
            return String(localized: "Saved \(name)'s stages, environments and vault owner.", table: "AddProject", bundle: .cherry)

        case .vault:
            guard let sync = vaultSync else { throw Problem(description: String(localized: "The vaults are not ready yet. Retry in a moment.", table: "AddProject", bundle: .cherry)) }
            await sync.ensure([name])
            let status = await sync.status().first { $0.project == name }
            if let problem = status?.problem { throw Problem(description: problem) }
            let folder = status?.folder.path ?? vaultFolder(name).path
            if let repo = status?.repo { return String(localized: "The vault is at \(folder), pushed to \(repo).", table: "AddProject", bundle: .cherry) }
            if sheet.usesGitHubWorkspace {
                guard let owner = vaultOwner(repos: sheet.repos.map(\.github), override: sheet.vaultOwner) else {
                    throw Problem(description: String(localized: "Choose a GitHub owner for the vault.", table: "GitHubRepos", bundle: .cherry))
                }
                if let failure = await sync.createRepo(project: name, owner: owner) {
                    throw Problem(description: String(localized: "GitHub could not create the private vault repository. \(failure)", table: "GitHubRepos", bundle: .cherry))
                }
                return String(localized: "Created the private vault repository \(owner)/\(vaultRepoName(project: name)).", table: "GitHubRepos", bundle: .cherry)
            }
            offerRepoAgain(name)
            return String(localized: "The vault is at \(folder). Cherry Flow offers its private repo now.", table: "AddProject", bundle: .cherry)

        case .createRemote(let repo):
            projectSays(String(localized: "Creating \(repo)", table: "AddProject", bundle: .cherry), token)
            let ours = d.createdRepos.contains(repo)
            let line = try await Task.detached { try createPrivateRepo(repo, runner: runner, createdByUs: ours) }.value
            // The line is in his language: compared with the one createPrivateRepo gives for a repo it just created.
            if line == coreText("Created %@ on GitHub, private.", table: "AddProject", repo) { changeProjectDraft { $0.createdRepos.insert(repo) } }
            return line

        case .push(let repo):
            let r = try sheetRepo(repo)
            // Detection's answer, or the file on disk now: either one means the check runs.
            let check = detectedRepo(r.folder)?.hasPrivacyCheck == true
                || FileManager.default.fileExists(atPath: URL(fileURLWithPath: r.folder).appendingPathComponent("scripts/check-private.sh").path)
            return try await Task.detached { try pushBase(folder: r.folder, repo: repo, branch: r.baseBranch, hasPrivacyCheck: check, runner: runner) }.value

        case .t3Project, .t3Workspace:
            guard let t3ctl = t3ctlPath else { throw Problem(description: String(localized: "The dispatcher's t3ctl could not be found. Set it in Settings ▸ Advanced, then Retry.", table: "AddProject", bundle: .cherry)) }
            let folder: String
            if case .t3Project(let path) = kind {
                folder = path
            } else {
                let root = AppModel.support.appendingPathComponent("workspaces", isDirectory: true)
                let workspace = root.appendingPathComponent(name, isDirectory: true)
                guard workspace.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
                      workspace.standardizedFileURL.path != root.standardizedFileURL.path,
                      (try? FileManager.default.destinationOfSymbolicLink(atPath: workspace.path)) == nil else {
                    throw Problem(description: String(localized: "Use a project name that can name a workspace.", table: "GitHubRepos", bundle: .cherry))
                }
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
                folder = workspace.path
            }
            let t3 = findTool("t3", path: runner.environment?["PATH"], home: FileManager.default.homeDirectoryForCurrentUser)
            let added = d.t3Added.contains(folder)
            let found: (id: String, done: String)
            do { found = try await Task.detached { try addT3Project(folder: folder, t3: t3, t3ctl: t3ctl, runner: runner, alreadyAdded: added) }.value }
            catch let f as SetupFailure {
                if f.afterAdd, owns(token), projectDraft?.id == draft { changeProjectDraft { $0.t3Added.insert(folder) } } // a Retry only looks it up
                throw f
            }
            // The folder's repos, and the repos inside a folder holding several, share this one T3 project.
            guard owns(token), projectDraft?.id == draft else { return found.done }
            let detected = d.detected
            changeProjectDraft { d in
                d.t3Added.insert(folder)
                guard var s = d.sheet else { return }
                for i in s.repos.indices where kind == .t3Workspace || t3Folder(for: s.repos[i].folder, detected: detected) == folder || s.repos[i].folder == folder {
                    s.repos[i].t3Project = found.id
                }
                d.sheet = s
            }
            return found.done

        case .dispatcher:
            let detected = d.detected
            let missing = sheet.repos.filter { ($0.t3Project ?? sheet.existing.t3Projects[$0.folder] ?? sheet.existing.t3Projects[t3Folder(for: $0.folder, detected: detected)]) == nil }.map(\.github)
            if !missing.isEmpty { throw Problem(description: String(localized: "T3 has no project for \(missing.joined(separator: ", ")) yet: finish its T3 step first.", table: "AddProject", bundle: .cherry)) }
            let picks = configPicks(), data = configData
            let pickProblems = addedPicksProblems(settings: appSettings, configPicks: picks)
            if !pickProblems.isEmpty { throw Problem(description: pickProblems.joined(separator: " ")) }
            let kitProblems = addedProblems(sheet: sheet, configData: data)
            if !kitProblems.isEmpty { throw Problem(description: kitProblems.joined(separator: " ")) }
            let own = Set(configRepoBusinesses().keys.map { $0.lowercased() })
            var added = dispatcherRegistration(sheet, picks: picks)
            added.repos = added.repos.filter { !own.contains($0.key.lowercased()) } // config.json serves those already
            var s = step9(name)
            s.added = mergedAdded(added, into: s.added) // Add project… again keeps the repos added before
            added = s.added ?? added
            let refused = setStep9(name, s) // also rewrites the overrides file
            if !refused.isEmpty { throw Problem(description: refused.joined(separator: " ")) }
            readServedRepos()
            let list = added.repos.keys.sorted().joined(separator: ", ")
            let gets = list.isEmpty ? String(localized: "The dispatcher gets the \(added.business) business (WIP \(added.wip)).", table: "AddProject", bundle: .cherry)
                : String(localized: "The dispatcher gets the \(added.business) business (WIP \(added.wip)) and \(list).", table: "AddProject", bundle: .cherry)
            return overridesApplied ? gets : String(localized: "\(gets) The dispatcher takes them once its step 9 and 10 kits are applied.", table: "AddProject", bundle: .cherry)

        case .onboardingCards:
            // Repos whose GitHub steps are done or not needed: their cards can point at GitHub.
            let pending = Set(d.steps.compactMap { s -> String? in
                switch s.kind { case .createRemote(let r), .push(let r): isFinished(s.state) ? nil : r; default: nil }
            })
            let cards = onboardingCards(sheet, detected: d.detected, ready: Set(sheet.repos.map(\.github)).subtracting(pending))
            return try await createOnboardingCards(cards)

        case .starterNote:
            guard let sync = vaultSync else { throw Problem(description: String(localized: "The vaults are not ready yet. Retry in a moment.", table: "AddProject", bundle: .cherry)) }
            let text = projectOverviewNote(sheet, detected: d.detected, now: Date())
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem(description: String(localized: "There is no overview to write yet.", table: "AddProject", bundle: .cherry)) }
            await sync.add(starterNoteEvent(project: name, text: text, at: Date()))
            return String(localized: "\"Project Overview.md\" goes to the vault with its next write (an existing one is kept).", table: "AddProject", bundle: .cherry)
        }
    }

    /// Creates the onboarding cards not on the board yet (Add project… and Add repo…). A fresh read of the board first, so a Retry
    /// makes no doubles.
    func createOnboardingCards(_ cards: [(title: String, desc: String)]) async throws -> String {
        if cards.isEmpty { return String(localized: "No onboarding cards were needed.", table: "AddProject", bundle: .cherry) }
        guard onCherry else { throw Problem(description: String(localized: "Cards can be created only on Cherry Flow's own board.", table: "AddProject", bundle: .cherry)) }
        // A fresh read of the board first, so a Retry creates only the cards not on it yet.
        let asked = Date()
        hurryTrello()
        var waited = 0.0
        while (trello.lastGood ?? .distantPast) < asked, waited < 30 { try await Task.sleep(for: .seconds(0.5)); waited += 0.5 }
        guard (trello.lastGood ?? .distantPast) >= asked, let lists = trello.value else {
            throw Problem(description: String(localized: "The board could not be read just now, so no card was created (a Retry must not make doubles). Retry in a moment.", table: "AddProject", bundle: .cherry))
        }
        let names = Set(lists.flatMap(\.cards).map(\.name))
        var made = 0
        for c in cards where !names.contains(c.title) {
            guard await createTask(title: c.title, desc: c.desc, in: .toDo) else { throw Problem(description: String(localized: "\"\(c.title)\" could not be created. Retry creates the cards still missing.", table: "AddProject", bundle: .cherry)) }
            made += 1
        }
        return made == cards.count ? addProjectCounted(made) { String(localized: "Created \(made) onboarding cards in To Do.", table: "AddProject", bundle: .cherry, locale: $0) } : addProjectCounted(made) { String(localized: "Created \(made) onboarding cards in To Do; the others were already there.", table: "AddProject", bundle: .cherry, locale: $0) }
    }

    /// What already exists for the name (upgrade in place): the board, the vault and T3 here, worked out by `existingProject`.
    func existingHere(name: String, folders: [String]) async -> ExistingProject {
        let vault = vaultFolder(name)
        var t3: [(id: String, title: String, root: String)] = []
        if !folders.isEmpty, let t3ctl = t3ctlPath {
            let runner = setupRunner
            let out = await Task.detached { runner.run(["node", t3ctl, "projects"], in: FileManager.default.temporaryDirectory) }.value
            t3 = parseT3Projects(out.out)
        }
        var e = existingProject(name: name, cards: snapshot.tasks.filter { $0.project.caseInsensitiveCompare(name) == .orderedSame }.count,
                                vaultFolder: FileManager.default.fileExists(atPath: vault.path) ? vault.path : nil,
                                vaultRepo: vaultStatus.first { $0.project == name }?.repo,
                                configData: configData, added: step9ByProject, t3Projects: t3, folders: folders)
        if e.business == nil { e.business = projectBusiness()(name) }
        return e
    }
}
