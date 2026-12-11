import Foundation
import CherryCore

// Step 10: Add project…, the app side (part 2). The UI (part 5) calls these. One draft at a time, saved in project-drafts.json so a
// half-done setup survives a restart. Detection is part 1's, the interviewer's prompts part 3's; this file runs them and the checklist.

/// The running interview or checklist, so Cancel can stop it.
@MainActor private var projectWork: Task<Void, Never>?
@MainActor private var projectDraftRead = false
/// What `retryProjectStep` runs again: the detection or interviewer turn that failed before Lock.
@MainActor private var projectRetry: (() -> Void)?

extension AppModel {
    private var projectDraftsFile: URL { AppModel.support.appendingPathComponent("project-drafts.json") }

    /// Reads project-drafts.json once (the UI calls this when it opens; `startAddProject` too).
    func loadProjectDraft() {
        guard !projectDraftRead else { return }
        projectDraftRead = true
        guard !sample, projectDraft == nil, let data = try? Data(contentsOf: projectDraftsFile) else { return }
        if let saved = try? JSONDecoder().decode([ProjectDraft].self, from: data) {
            projectDraft = saved.last
            // A step that was running when the app quit runs again.
            projectDraft?.steps = projectDraft?.steps.map { var s = $0; if s.state == .running { s.state = .waiting }; return s } ?? []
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

    /// GUI apps get a short PATH: git, gh, t3 and node live in Homebrew's folders, ~/.local/bin or the dispatcher's node folder.
    private var setupRunner: ProcessRunner {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        let node = Node.find(dispatcher: folder)?.path
        env["PATH"] = ([node, "/opt/homebrew/bin", "/usr/local/bin", home, env["PATH"] ?? "/usr/bin:/bin"] as [String?]).compactMap { $0 }.joined(separator: ":")
        return ProcessRunner(environment: env)
    }

    private var t3ctlPath: String? { appSettings.upkeep.t3ctlPath.flatMap { $0.isEmpty ? nil : $0 } ?? helper?.t3ctl }

    /// Repos (and their business) config.json serves, for the sheet's clash checks.
    private func configRepoBusinesses() -> [String: String] {
        struct C: Decodable { struct R: Decodable { var business: String? }; var repos: [String: R]? }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")),
              let c = try? JSONDecoder().decode(C.self, from: data) else { return [:] }
        return (c.repos ?? [:]).mapValues { $0.business ?? "the dispatcher" }
    }

    // MARK: Start and interview

    /// Starts Add project… for the picked folders: detection, what exists for `name`, the first sheet, the interviewer.
    func startAddProject(name: String, folders: [URL]) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard projectBusy == nil, !name.isEmpty, !folders.isEmpty else { return }
        projectBusy = "Reading the folders"
        loadProjectDraft()
        projectWork?.cancel()
        projectProblem = nil; projectRetry = nil
        projectStartForm = ("", [])
        addingProject = true
        let paths = folders.map(\.path)
        var draft = ProjectDraft(id: UUID().uuidString, folders: paths, created: Date())
        let detected: [DetectedRepo]
        if sample {
            try? await Task.sleep(for: .seconds(0.8))
            detected = paths.map { DetectedRepo(folder: $0, github: "acme/\(URL(fileURLWithPath: $0).lastPathComponent.lowercased())", isGit: true, stack: ["Swift"]) }
        } else {
            let runner = setupRunner
            detected = await Task.detached {
                paths.map { path -> DetectedRepo in
                    var d = detectFolder(path, runner: runner)
                    func checks(_ r: inout DetectedRepo) { if let gh = r.github { r.requiredChecks = requiredChecks(repo: gh, branch: r.baseBranch, runner: runner) } }
                    checks(&d)
                    for i in d.children.indices { checks(&d.children[i]) }
                    return d
                }
            }.value
        }
        let existing = sample ? ExistingProject() : await existingProject(name: name, folders: paths)
        let owner = vaultOwner(repos: detected.flatMap { [$0.github] + $0.children.map(\.github) }.compactMap { $0 }, override: projectBook.projects[name]?.vaultOwner)
        draft.detected = detected
        draft.sheet = draftSheet(name: name, detected: detected, existing: existing, owner: owner)
        projectDraft = draft
        saveProjectDraft()
        projectBusy = "The interviewer is reading the folders"
        let prompt = projectInterviewPrompt(sheet: draft.sheet ?? ProjectSheet(name: name, business: name.lowercased()), detected: detected)
        projectWork = Task { await interview(first: prompt) }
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
        guard projectBusy == nil, !text.isEmpty, projectQuestion != nil, let sheet = projectDraft?.sheet else { return }
        projectBusy = "The interviewer is thinking"
        projectProblem = nil
        changeProjectDraft { $0.answers.append(text) }
        let prompt = projectInterviewTurnPrompt(answer: text, sheet: sheet)
        projectWork = Task { await interview(next: prompt) }
    }

    /// He edited the sheet: saved, and the fields he changed are his (the interviewer's proposal leaves them alone).
    /// Name and business stay as started (the UI does not offer them).
    func editProjectSheet(_ new: ProjectSheet) {
        guard let old = projectDraft?.sheet, projectDraft?.locked == false else { return }
        var s = new
        s.name = old.name; s.business = old.business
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
                let before = old.repos.first { $0.folder == r.folder }
                if r.repoRules != before?.repoRules { d.edited.insert("repos.\(r.folder).repoRules") }
                if r.verifierRules != before?.verifierRules { d.edited.insert("repos.\(r.folder).verifierRules") }
            }
            d.sheet = s
        }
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
        projectProblem = nil; projectRetry = nil
        addingProject = false
        saveProjectDraft()
    }

    /// Starts the interviewer's thread (`first`) or sends the next turn (`next`), reads the reply (one fix request if it can't be
    /// read) and shows the question or fills the sheet.
    private func interview(first: String? = nil, next: String? = nil) async {
        do {
            let turn: ProjectInterviewTurn
            if sample {
                try await Task.sleep(for: .seconds(1.2))
                turn = (projectDraft?.answers.isEmpty ?? true)
                    ? .ask(ProjectQuestion(question: "What is this project for, in one sentence?", why: "The sample interviewer asks one question.", options: ["A shop", "An internal tool"]))
                    : .propose(purpose: projectDraft?.answers.last ?? "", risk: "Sample: nothing real.", rules: [:], stages: [.prod], devName: nil, prodName: "production")
            } else {
                turn = try await interviewTurn(first: first, next: next)
            }
            try Task.checkCancellation()
            switch turn {
            case .ask(let q):
                let shown = (try? JSONEncoder().encode(q)).map { String(decoding: $0, as: UTF8.self) } ?? q.question
                changeProjectDraft { $0.asked.append(shown) }
            case .propose(let purpose, let risk, let rules, let stages, let devName, let prodName):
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
                        let f = s.repos[i].folder
                        if !mine.contains("repos.\(f).repoRules"), let repoRules = r.first { s.repos[i].repoRules = repoRules }
                        if !mine.contains("repos.\(f).verifierRules"), r.count > 1 { s.repos[i].verifierRules = r[1] }
                    }
                    d.sheet = s
                }
                if let t = projectDraft?.thread, !sample { settleHelper(t) }
            }
            projectBusy = nil
        } catch is CancellationError {
        } catch {
            projectBusy = nil
            // He can try the same turn again, or fill the sheet himself and lock it.
            projectProblem = "The interviewer stopped: \(error)"
            projectRetry = { [weak self] in
                guard let self, self.projectBusy == nil else { return }
                self.projectBusy = "The interviewer is thinking"
                projectWork = Task { await self.interview(first: first, next: next) }
            }
        }
    }

    private func interviewTurn(first: String?, next: String?) async throws -> ProjectInterviewTurn {
        guard let helper else { throw Problem(description: "The dispatcher's settings could not be read") }
        guard let node = Node.find(dispatcher: folder) else { throw Problem(description: "The node command was not found") }
        // An existing T3 project runs the interviewer (read-only, given the new folders' paths): the new one may not exist yet.
        guard let repo = taskRepos.first(where: { helper.repos[$0] != nil }), let host = helper.repos[repo] else {
            throw Problem(description: "The dispatcher has no T3 project to run the interviewer in")
        }
        let name = projectDraft?.sheet?.name ?? "project"
        var thread = projectDraft?.thread, turn = 1
        if let next, let t = thread {
            turn = ((await readTalk(t))?.turns.count ?? 0) + 1
            _ = try await node.run(prompt: next) { helperSend(helper, thread: t, promptFile: $0) }
        } else {
            let said = try await withAppPick(.interviewer, repo: repo, project: name) { pick in
                try await node.run(prompt: first ?? "") { [helper.t3ctl, "new", "--project", host.project, "--title", "Cherry Flow add project \(name) interviewer"]
                    + (pick.map { modelArguments($0) } ?? ["--provider", "claudeAgent", "--model", "claude-opus-5-5"]) + ["--prompt-file", $0] }
            }
            guard let t = startedThread(said) else { throw Problem(description: "T3 did not name the new thread") }
            changeProjectDraft { $0.thread = t }
            thread = t
        }
        guard let thread else { throw Problem(description: "The interviewer has no thread") }
        let reply = try await featureAnswer(in: thread, turn: turn)
        if let parsed = parseProjectTurn(reply) { return parsed }
        let fix = "Your last reply could not be read. Send the same reply again as one JSON object between a line `=== REPLY ===` and a line `=== END ===`, in the shape you were given at the start. Change nothing else."
        let fixTurn = ((await readTalk(thread))?.turns.count ?? turn) + 1
        _ = try await node.run(prompt: fix) { helperSend(helper, thread: thread, promptFile: $0) }
        let again = try await featureAnswer(in: thread, turn: fixTurn)
        guard let parsed = parseProjectTurn(again) else { throw Problem(description: "The interviewer answered twice in a way Cherry Flow could not read") }
        return parsed
    }

    // MARK: Lock and checklist

    /// Problems that block locking. Empty: locked, and the checklist is planned.
    func lockProjectSheet(_ sheet: ProjectSheet) -> [String] {
        let configData = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json"))
        var businesses = configData.flatMap { dispatcherBusinesses(config: $0) } ?? []
        var repos = configRepoBusinesses()
        for (name, s) in step9ByProject where name != sheet.name {
            guard let a = s.added, a.building else { continue }
            businesses.insert(a.business.lowercased())
            for r in a.repos.keys where repos[r] == nil { repos[r] = name }
        }
        // Upgrade in place: what this project already has is not a clash.
        if let own = sheet.existing.business?.lowercased() { businesses.remove(own) }
        for r in sheet.existing.repos { repos[r] = nil }
        let problems = sheetProblems(sheet, otherBusinesses: businesses, otherRepos: repos)
            + (sample ? [] : addedPicksProblems(settings: appSettings, configPicks: configPicks()))
        guard problems.isEmpty else { return problems }
        projectWork?.cancel(); projectWork = nil; projectBusy = nil // locking ends the interview
        if projectDraft == nil { projectDraft = ProjectDraft(id: UUID().uuidString, folders: sheet.repos.map(\.folder), created: Date()) }
        changeProjectDraft { d in d.sheet = sheet; d.locked = true; d.steps = setupPlan(sheet) }
        if let t = projectDraft?.thread, !sample { settleHelper(t) }
        return []
    }

    /// Runs every waiting step it may run without asking; stops at a step that needs his approval, or one that failed.
    func runProjectSetup() async {
        guard projectBusy == nil else { return } // one run at a time
        projectBusy = "Setting up"
        await runSteps()
    }

    /// The checklist, in order, with `projectBusy` already set by the caller; clears it at the end.
    private func runSteps() async {
        while let d = projectDraft, d.locked, let i = d.steps.firstIndex(where: { !isFinished($0.state) }) {
            guard d.steps[i].state == .waiting else { break } // needs his approval, or failed: he decides
            let step = d.steps[i]
            changeProjectDraft { $0.steps[i].state = .running }
            projectBusy = "Setting up: \(stepTitle(step.kind))"
            let state: SetupStepState
            if sample {
                try? await Task.sleep(for: .seconds(0.6))
                state = .done("Sample: nothing was written.")
            } else {
                do { state = .done(try await run(step.kind)) } catch { state = .failed("\(error)") }
            }
            guard projectDraft?.id == d.id else { break } // cancelled meanwhile
            changeProjectDraft { $0.steps[i].state = state }
        }
        projectBusy = nil
    }

    private func isFinished(_ s: SetupStepState) -> Bool {
        switch s { case .done, .skipped: true; default: false }
    }

    private func stepTitle(_ k: SetupStepKind) -> String {
        switch k {
        case .settings: "project settings"
        case .vault: "the vault"
        case .createRemote(let r): "creating \(r)"
        case .push(let r): "pushing to \(r)"
        case .t3Project(let f): "the T3 project for \(URL(fileURLWithPath: f).lastPathComponent)"
        case .dispatcher: "the dispatcher"
        case .onboardingCards: "onboarding cards"
        case .starterNote: "the starter note"
        }
    }

    /// His yes to a step that asks (create a GitHub repo, the first push).
    func approveSetupStep(_ id: String) async {
        guard projectBusy == nil, let i = projectDraft?.steps.firstIndex(where: { $0.id == id }), projectDraft?.steps[i].state == .needsApproval else { return }
        projectBusy = "Setting up"
        changeProjectDraft { $0.steps[i].state = .waiting }
        await runSteps()
    }

    /// Runs one failed step again.
    func retrySetupStep(_ id: String) async {
        guard projectBusy == nil, let i = projectDraft?.steps.firstIndex(where: { $0.id == id }), case .failed? = projectDraft?.steps[i].state else { return }
        projectBusy = "Setting up"
        changeProjectDraft { $0.steps[i].state = .waiting }
        await runSteps()
    }

    /// Drops the draft. Steps already done stay done (nothing is undone).
    func cancelAddProject() {
        projectWork?.cancel(); projectWork = nil
        if let t = projectDraft?.thread, !sample, projectDraft?.locked == false { settleHelper(t) }
        projectDraft = nil
        projectBusy = nil
        projectProblem = nil; projectRetry = nil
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
        guard let r = projectDraft?.sheet?.repos.first(where: { $0.github == github }) else { throw Problem(description: "\(github) is no longer on the sheet") }
        return r
    }

    private func detectedRepo(_ folder: String) -> DetectedRepo? {
        let all = (projectDraft?.detected ?? []).flatMap { [$0] + $0.children }
        return all.first { $0.folder == folder }
    }

    private func run(_ kind: SetupStepKind) async throws -> String {
        guard let sheet = projectDraft?.sheet else { throw Problem(description: "The sheet is gone") }
        let name = sheet.name, runner = setupRunner
        switch kind {
        case .settings:
            var s = projectBook.projects[name] ?? ProjectSettings(stages: sheet.stages)
            s.stages = sheet.stages
            s.devName = sheet.devName ?? s.devName; s.devURL = sheet.devURL ?? s.devURL
            s.prodName = sheet.prodName ?? s.prodName; s.prodURL = sheet.prodURL ?? s.prodURL
            s.vaultOwner = sheet.vaultOwner ?? s.vaultOwner
            var step9 = s.step9 ?? ProjectStep9()
            if step9.business == nil { step9.business = sheet.existing.business ?? sheet.business.lowercased() }
            s.step9 = step9
            setProjectSettings(name, s)
            return "Saved \(name)'s stages, environments and vault owner."

        case .vault:
            guard let sync = vaultSync else { throw Problem(description: "The vaults are not ready yet. Retry in a moment.") }
            await sync.ensure([name])
            let status = await sync.status().first { $0.project == name }
            if let problem = status?.problem { throw Problem(description: problem) }
            let folder = status?.folder.path ?? vaultFolder(name).path
            if let repo = status?.repo { return "The vault is at \(folder), pushed to \(repo)." }
            offerRepoAgain(name)
            return "The vault is at \(folder). Cherry Flow offers its private repo now."

        case .createRemote(let repo):
            projectBusy = "Creating \(repo)"
            return try await Task.detached { try createPrivateRepo(repo, runner: runner) }.value

        case .push(let repo):
            let r = try sheetRepo(repo), check = detectedRepo(r.folder)?.hasPrivacyCheck
                ?? FileManager.default.fileExists(atPath: URL(fileURLWithPath: r.folder).appendingPathComponent("scripts/check-private.sh").path)
            return try await Task.detached { try pushBase(folder: r.folder, repo: repo, branch: r.baseBranch, hasPrivacyCheck: check, runner: runner) }.value

        case .t3Project(let folder):
            guard let t3ctl = t3ctlPath else { throw Problem(description: "The dispatcher's t3ctl could not be found. Set it in Settings ▸ Advanced, then Retry.") }
            let t3 = findTool("t3", path: runner.environment?["PATH"], home: FileManager.default.homeDirectoryForCurrentUser)
            let found = try await Task.detached { try addT3Project(folder: folder, t3: t3, t3ctl: t3ctl, runner: runner) }.value
            changeProjectDraft { d in
                guard var s = d.sheet else { return }
                for i in s.repos.indices where s.repos[i].folder == folder { s.repos[i].t3Project = found.id }
                d.sheet = s
            }
            return found.done

        case .dispatcher:
            let missing = sheet.repos.filter { ($0.t3Project ?? sheet.existing.t3Projects[$0.folder]) == nil }.map(\.github)
            if !missing.isEmpty { throw Problem(description: "T3 has no project for \(missing.joined(separator: ", ")) yet: finish its T3 step first.") }
            let picks = configPicks()
            let pickProblems = addedPicksProblems(settings: appSettings, configPicks: picks)
            if !pickProblems.isEmpty { throw Problem(description: pickProblems.joined(separator: " ")) }
            var s = step9(name)
            s.added = addedProject(from: sheet, settings: appSettings, configPicks: picks)
            let refused = setStep9(name, s) // also rewrites the overrides file
            if !refused.isEmpty { throw Problem(description: refused.joined(separator: " ")) }
            readServedRepos()
            let applied = overridesApplied ? "" : " The dispatcher takes them once its step 9 and 10 kits are applied."
            return "The dispatcher gets the \(sheet.business) business (WIP \(sheet.wip)) and \(sheet.repos.map(\.github).joined(separator: ", ")).\(applied)"

        case .onboardingCards:
            let cards = onboardingCards(sheet)
            if cards.isEmpty { return "No onboarding cards were needed." }
            guard onCherry else { throw Problem(description: "Cards can be created only on Cherry Flow's own board.") }
            // A retry creates only the cards not on the board yet.
            let names = Set((trello.value ?? []).flatMap(\.cards).map(\.name))
            var made = 0
            for c in cards where !names.contains(c.title) {
                guard await createTask(title: c.title, desc: c.desc, in: .toDo) else { throw Problem(description: "\"\(c.title)\" could not be created. Retry creates the cards still missing.") }
                made += 1
            }
            return made == cards.count ? "Created \(made) onboarding card\(made == 1 ? "" : "s") in To Do." : "Created \(made) onboarding cards in To Do; the others were already there."

        case .starterNote:
            guard let sync = vaultSync else { throw Problem(description: "The vaults are not ready yet. Retry in a moment.") }
            let text = projectOverviewNote(sheet, now: Date())
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem(description: "There is no overview to write yet.") }
            await sync.add(starterNoteEvent(project: name, text: text, at: Date()))
            return "\"Project Overview.md\" goes to the vault with its next write (an existing one is kept)."
        }
    }

    // MARK: TEMP until part 1 — the merge deletes this block and uses part 1's ProjectDetect.swift.

    /// TEMP until part 1: what exists for the name.
    fileprivate func existingProject(name: String, folders: [String]) async -> ExistingProject {
        var e = ExistingProject()
        e.cards = snapshot.tasks.filter { $0.project == name }.count
        let vault = vaultFolder(name)
        if FileManager.default.fileExists(atPath: vault.path) { e.vaultFolder = vault.path }
        e.vaultRepo = vaultStatus.first { $0.project == name }?.repo
        e.business = projectBusiness()(name) ?? step9(name).added?.business
        let served = Set(taskRepos)
        e.repos = Array(Set(snapshot.tasks.filter { $0.project == name }.compactMap(\.repo)).intersection(served)).sorted()
        if let t3ctl = t3ctlPath {
            let runner = setupRunner
            let out = await Task.detached { runner.run(["node", t3ctl, "projects"], in: FileManager.default.temporaryDirectory) }.value
            for p in parseT3Projects(out.out) {
                for f in folders where p.workspaceRoot.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == f.trimmingCharacters(in: CharacterSet(charactersIn: "/")) { e.t3Projects[f] = p.id }
            }
        }
        return e
    }
}

/// TEMP until part 1: `t3ctl projects` lines, `<id>  <title>  <workspaceRoot>`.
fileprivate func parseT3Projects(_ output: String) -> [(id: String, title: String, workspaceRoot: String)] {
    output.split(whereSeparator: \.isNewline).compactMap { line in
        let f = line.components(separatedBy: "  ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return f.count >= 3 ? (f[0], f[1..<(f.count - 1)].joined(separator: "  "), f[f.count - 1]) : nil
    }
}

/// TEMP until part 1: one folder's git facts (no stack detection).
fileprivate func detectFolder(_ folder: String, runner: any CommandRunner) -> DetectedRepo {
    let dir = URL(fileURLWithPath: folder, isDirectory: true), files = FileManager.default
    func git(_ args: String...) -> String? {
        let r = runner.run(["git"] + args, in: dir)
        let s = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.status == 0 && !s.isEmpty ? s : nil
    }
    func has(_ p: String) -> Bool { files.fileExists(atPath: dir.appendingPathComponent(p).path) }
    var d = DetectedRepo(folder: folder)
    d.isGit = has(".git")
    d.hasAgentsFile = has("AGENTS.md") || has("CLAUDE.md")
    d.hasPrivacyCheck = has("scripts/check-private.sh")
    d.ciFiles = ((try? files.contentsOfDirectory(atPath: dir.appendingPathComponent(".github/workflows").path)) ?? [])
        .filter { $0.hasSuffix(".yml") || $0.hasSuffix(".yaml") }.sorted().map { ".github/workflows/" + $0 }
    guard d.isGit else {
        let subs = ((try? files.contentsOfDirectory(atPath: folder)) ?? []).sorted()
            .filter { files.fileExists(atPath: dir.appendingPathComponent($0).appendingPathComponent(".git").path) }
        d.children = subs.map { detectFolder(dir.appendingPathComponent($0).path, runner: runner) }
        return d
    }
    if let url = git("remote", "get-url", "origin") {
        if let r = url.range(of: "github.com") {
            var rest = String(url[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ":/"))
            if rest.hasSuffix(".git") { rest.removeLast(4) }
            d.github = rest.split(separator: "/").count == 2 ? rest : nil
        } else { d.otherRemote = url }
    }
    d.baseBranch = git("symbolic-ref", "--short", "refs/remotes/origin/HEAD").map { $0.hasPrefix("origin/") ? String($0.dropFirst(7)) : $0 }
        ?? git("branch", "--show-current") ?? "main"
    d.dirty = git("status", "--porcelain") != nil
    return d
}

/// TEMP until part 1: the base branch's required checks from classic protection (404: none). Nil when gh could not tell.
fileprivate func requiredChecks(repo: String, branch: String, runner: any CommandRunner) -> [String]? {
    let r = runner.run(["gh", "api", "repos/\(repo)/branches/\(branch)/protection/required_status_checks"], in: FileManager.default.temporaryDirectory)
    if r.status != 0 { return (r.err + r.out).contains("404") || (r.err + r.out).contains("Not Found") || (r.err + r.out).contains("not protected") ? [] : nil }
    struct C: Decodable { var contexts: [String]? }
    return (try? JSONDecoder().decode(C.self, from: Data(r.out.utf8)))?.contexts ?? []
}
