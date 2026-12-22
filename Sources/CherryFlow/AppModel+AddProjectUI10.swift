import Foundation
import CherryCore

// Step 10, part 5: the words the Add project… window shows. Plain functions over the shared shapes, with no SwiftUI: the Linux
// check (linux-check/make.sh) copies every AppModel+*.swift file, so it compiles these too. AddProjectView.swift is not compiled there.

/// A count sentence from the AddProject catalog: `text` gets the locale whose plural rules to use (the app's language), and
/// the count is then written in the user's own number format (١٬٢٣٤ in ar_EG), as CF-220's `countText` does.
func addProjectCounted(_ n: Int, _ text: (Locale) -> String) -> String {
    let language = Bundle.cherry.preferredLocalizations.first ?? "en"
    return withUserDigits(text(Locale(identifier: language)), n, language: language)
}

/// A folder as he knows it: ~ for his home.
func shortFolder(_ path: String) -> String {
    let home = NSHomeDirectory()
    return path.hasPrefix(home + "/") ? "~" + String(path.dropFirst(home.count)) : path
}

/// The name Add project… suggests for the picked folders: the first folder's name.
func suggestedProjectName(_ folders: [URL]) -> String { folders.first?.lastPathComponent ?? "" }

/// One fact about a detected folder: its label, its value, and whether it asks for his attention (amber).
struct DetectionFact: Equatable {
    var label: String
    var value: String
    var warn = false
}

/// What a detected folder says, line by line, as the window shows it.
func detectionFacts(_ r: DetectedRepo, t3Project: String?) -> [DetectionFact] {
    var facts: [DetectionFact] = []
    let t3 = DetectionFact(label: String(localized: "T3 project", table: "AddProject", bundle: .cherry), value: t3Project.map { String(localized: "found (\($0))", table: "AddProject", bundle: .cherry) } ?? String(localized: "will be created", table: "AddProject", bundle: .cherry))
    // A folder holding several repos: each repo has its own row, so this one only says what it holds and its T3 project.
    if !r.isGit && !r.children.isEmpty {
        return [DetectionFact(label: String(localized: "Holds", table: "AddProject", bundle: .cherry), value: addProjectCounted(r.children.count) { String(localized: "\(r.children.count) repos", table: "AddProject", bundle: .cherry, locale: $0) }), t3]
    }
    if !r.isGit && r.children.isEmpty { facts.append(DetectionFact(label: "Git", value: String(localized: "not a git repository", table: "AddProject", bundle: .cherry), warn: true)) }
    if let gh = r.github {
        facts.append(DetectionFact(label: "GitHub", value: gh))
    } else {
        facts.append(DetectionFact(label: "GitHub", value: String(localized: "no GitHub remote — a private repo will be offered", table: "AddProject", bundle: .cherry), warn: true))
        if let other = r.otherRemote { facts.append(DetectionFact(label: String(localized: "Other remote", table: "AddProject", bundle: .cherry), value: String(localized: "\(other) (shown, not used)", table: "AddProject", bundle: .cherry))) }
    }
    facts.append(DetectionFact(label: String(localized: "Base branch", table: "AddProject", bundle: .cherry), value: r.baseBranch))
    if r.dirty { facts.append(DetectionFact(label: String(localized: "Working tree", table: "AddProject", bundle: .cherry), value: String(localized: "uncommitted changes", table: "AddProject", bundle: .cherry), warn: true)) }
    facts.append(DetectionFact(label: "CI", value: r.ciFiles.isEmpty ? String(localized: "no CI files", table: "AddProject", bundle: .cherry) : r.ciFiles.joined(separator: ", ")))
    let checks: DetectionFact, required = String(localized: "Required checks", table: "AddProject", bundle: .cherry), none = String(localized: "none — a card will ask for one", table: "AddProject", bundle: .cherry)
    switch shownRequiredChecks(r) {
    case nil: checks = DetectionFact(label: required, value: r.github == nil ? none : String(localized: "not known (GitHub did not say)", table: "AddProject", bundle: .cherry), warn: true)
    case let list? where list.isEmpty: checks = DetectionFact(label: required, value: none, warn: true)
    case let list?: checks = DetectionFact(label: required, value: list.joined(separator: ", ")) // detection's stand-in translated, GitHub's names as they are
    }
    facts.append(checks)
    facts.append(DetectionFact(label: String(localized: "Agent rules", table: "AddProject", bundle: .cherry), value: r.hasAgentsFile ? String(localized: "AGENTS.md or CLAUDE.md present", table: "AddProject", bundle: .cherry) : String(localized: "no AGENTS.md — an onboarding card will write one", table: "AddProject", bundle: .cherry), warn: !r.hasAgentsFile))
    if r.hasPrivacyCheck { facts.append(DetectionFact(label: String(localized: "Privacy check", table: "AddProject", bundle: .cherry), value: String(localized: "scripts/check-private.sh runs before any push", table: "AddProject", bundle: .cherry))) }
    facts.append(t3)
    return facts
}

/// The picked folders and the repos inside a folder that holds several, in order, each once.
func detectedRows(_ detected: [DetectedRepo]) -> [DetectedRepo] {
    var seen = Set<String>(), rows: [DetectedRepo] = []
    for d in detected {
        for r in [d] + d.children where seen.insert(r.folder).inserted { rows.append(r) }
    }
    return rows
}

/// Upgrade in place: what the name already has, kept as it is.
func alreadyThere(_ sheet: ProjectSheet) -> [String] {
    let e = sheet.existing
    var lines: [String] = []
    if e.cards > 0 { lines.append(addProjectCounted(e.cards) { String(localized: "\(e.cards) cards on the board", table: "AddProject", bundle: .cherry, locale: $0) }) }
    if let v = e.vaultFolder { lines.append(String(localized: "Vault folder \(shortFolder(v))", table: "AddProject", bundle: .cherry)) }
    if let r = e.vaultRepo { lines.append(String(localized: "Vault repo \(r)", table: "AddProject", bundle: .cherry)) }
    if let b = e.business { lines.append(String(localized: "Dispatcher business \(b)", table: "AddProject", bundle: .cherry)) }
    for r in e.repos { lines.append(String(localized: "Repo \(r), already served", table: "AddProject", bundle: .cherry)) }
    for (folder, id) in e.t3Projects.sorted(by: { $0.key < $1.key }) { lines.append(String(localized: "T3 project \(id) for \(shortFolder(folder))", table: "AddProject", bundle: .cherry)) }
    return lines
}

/// What locking the sheet adds; nothing already there is touched.
func willBeAdded(_ sheet: ProjectSheet, detected: [DetectedRepo] = []) -> [String] {
    let e = sheet.existing
    var lines: [String] = []
    if e.vaultFolder == nil { lines.append(sheet.name.isEmpty ? String(localized: "Vault folder for the project", table: "AddProject", bundle: .cherry) : String(localized: "Vault folder for \(sheet.name)", table: "AddProject", bundle: .cherry)) }
    if e.vaultRepo == nil {
        lines.append(sheet.usesGitHubWorkspace
            ? String(localized: "Set up the vault and its private repository", table: "GitHubRepos", bundle: .cherry)
            : String(localized: "Private vault repo (offered once)", table: "AddProject", bundle: .cherry))
    }
    if e.business == nil { lines.append(String(localized: "Dispatcher business \(sheet.business), WIP \(sheet.wip)", table: "AddProject", bundle: .cherry)) }
    for r in sheet.repos where !e.repos.contains(r.github) {
        if r.createRemote { lines.append(String(localized: "PRIVATE GitHub repo \(r.github), then a push of \(r.baseBranch)", table: "AddProject", bundle: .cherry)) }
        let repo = r.github.isEmpty ? shortFolder(r.folder) : r.github
        lines.append(String(localized: "Repo \(repo) for the dispatcher (level C, no auto-merge)", table: "AddProject", bundle: .cherry))
    }
    if sheet.usesGitHubWorkspace {
        lines.append(String(localized: "Create the T3 workspace", table: "GitHubRepos", bundle: .cherry))
    } else {
        // One T3 project per folder: a folder holding several repos gets one for all of them.
        var t3Folders: [String] = []
        for r in sheet.repos where r.t3Project == nil {
            let f = t3Folder(for: r.folder, detected: detected)
            if e.t3Projects[f] == nil, e.t3Projects[r.folder] == nil, !t3Folders.contains(f) { t3Folders.append(f) }
        }
        for f in t3Folders { lines.append(String(localized: "T3 project for \(shortFolder(f))", table: "AddProject", bundle: .cherry)) }
    }
    lines.append(String(localized: "Onboarding cards in To Do", table: "AddProject", bundle: .cherry))
    lines.append(String(localized: "\"Project Overview\" note in the vault", table: "AddProject", bundle: .cherry))
    return lines
}

/// The base branch a push step pushes: the sheet's for that repo.
func pushBranch(_ repo: String, _ sheet: ProjectSheet?) -> String {
    sheet?.repos.first { $0.github == repo }?.baseBranch ?? "main"
}

/// A checklist row's title: the exact action, with the repo named for the two that ask.
func setupStepTitle(_ kind: SetupStepKind, sheet: ProjectSheet?) -> String {
    switch kind {
    case .settings: String(localized: "Save the project's settings: stages, environments, vault owner", table: "AddProject", bundle: .cherry)
    case .vault:
        if sheet?.usesGitHubWorkspace == true {
            String(localized: "Set up the vault and its private repository", table: "GitHubRepos", bundle: .cherry)
        } else {
            String(localized: "Vault folder, and the offer of its private repo", table: "AddProject", bundle: .cherry)
        }
    case .createRemote(let repo): String(localized: "Create the PRIVATE GitHub repo \(repo)", table: "AddProject", bundle: .cherry)
    case .push(let repo): String(localized: "Push \(pushBranch(repo, sheet)) to the PRIVATE repo \(repo)", table: "AddProject", bundle: .cherry)
    case .t3Workspace: String(localized: "Create the T3 workspace", table: "GitHubRepos", bundle: .cherry)
    case .t3Project(let folder): String(localized: "Create the T3 project for \(shortFolder(folder))", table: "AddProject", bundle: .cherry)
    case .dispatcher: String(localized: "Register the business and its repos with the dispatcher", table: "AddProject", bundle: .cherry)
    case .onboardingCards: String(localized: "Add the onboarding cards to To Do", table: "AddProject", bundle: .cherry)
    case .starterNote: String(localized: "Write \"Project Overview\" in the vault", table: "AddProject", bundle: .cherry)
    }
}

/// What a step waiting for his yes will do, in one line.
func setupApprovalNote(_ kind: SetupStepKind) -> String {
    switch kind {
    case .createRemote: String(localized: "Runs gh repo create --private. Cherry Flow stops if GitHub does not say the repo is private.", table: "AddProject", bundle: .cherry)
    case .push(let repo): String(localized: "Adds origin and pushes to the PRIVATE repo \(repo). When the repo has scripts/check-private.sh, it must pass first, on the branch pushed, and every earlier commit of that branch is checked against .private-words too (the first push sends the whole history).", table: "AddProject", bundle: .cherry)
    default: String(localized: "Waiting for your yes.", table: "AddProject", bundle: .cherry)
    }
}

/// The checklist is over: every step done or skipped (no step at all counts: nothing was missing).
func setupFinished(_ steps: [SetupStep]) -> Bool {
    steps.allSatisfy { s in
        switch s.state {
        case .done, .skipped: true
        default: false
        }
    }
}

/// Run has something to do: a step still waiting.
func setupHasWaiting(_ steps: [SetupStep]) -> Bool { steps.contains { $0.state == .waiting } }

/// The Approve button's words: what his yes does.
func setupApproveTitle(_ kind: SetupStepKind) -> String {
    switch kind {
    case .createRemote(let repo): String(localized: "Approve: create \(repo) (private)", table: "AddProject", bundle: .cherry)
    case .push(let repo): String(localized: "Approve: push to \(repo)", table: "AddProject", bundle: .cherry)
    default: String(localized: "Approve", table: "AddProject", bundle: .cherry)
    }
}

/// A step waits for his yes.
func setupNeedsApproval(_ steps: [SetupStep]) -> Bool { steps.contains { $0.state == .needsApproval } }

/// The stages in their order, as words: "local, dev, prod".
func sheetStagesText(_ stages: Set<StageKind>) -> String {
    let on = StageKind.allCases.filter { stages.contains($0) }.map(\.rawValue)
    return on.isEmpty ? String(localized: "no stages", table: "AddProject", bundle: .cherry) : on.joined(separator: ", ")
}
