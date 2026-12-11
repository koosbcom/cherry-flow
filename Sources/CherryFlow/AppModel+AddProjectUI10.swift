import Foundation
import CherryCore

// Step 10, part 5: the words the Add project… window shows. Plain functions over the shared shapes, with no SwiftUI: the Linux
// check (linux-check/make.sh) copies every AppModel+*.swift file, so it compiles these too. AddProjectView.swift is not compiled there.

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
    let t3 = DetectionFact(label: "T3 project", value: t3Project.map { "found (\($0))" } ?? "will be created")
    // A folder holding several repos: each repo has its own row, so this one only says what it holds and its T3 project.
    if !r.isGit && !r.children.isEmpty {
        return [DetectionFact(label: "Holds", value: r.children.count == 1 ? "1 repo" : "\(r.children.count) repos"), t3]
    }
    if !r.isGit && r.children.isEmpty { facts.append(DetectionFact(label: "Git", value: "not a git repository", warn: true)) }
    if let gh = r.github {
        facts.append(DetectionFact(label: "GitHub", value: gh))
    } else {
        facts.append(DetectionFact(label: "GitHub", value: "no GitHub remote — a private repo will be offered", warn: true))
        if let other = r.otherRemote { facts.append(DetectionFact(label: "Other remote", value: other + " (shown, not used)")) }
    }
    facts.append(DetectionFact(label: "Base branch", value: r.baseBranch))
    if r.dirty { facts.append(DetectionFact(label: "Working tree", value: "uncommitted changes", warn: true)) }
    facts.append(DetectionFact(label: "CI", value: r.ciFiles.isEmpty ? "no CI files" : r.ciFiles.joined(separator: ", ")))
    let checks: DetectionFact
    switch r.requiredChecks {
    case nil: checks = DetectionFact(label: "Required checks", value: r.github == nil ? "none — a card will ask for one" : "not known (GitHub did not say)", warn: true)
    case let list? where list.isEmpty: checks = DetectionFact(label: "Required checks", value: "none — a card will ask for one", warn: true)
    case let list?: checks = DetectionFact(label: "Required checks", value: list.joined(separator: ", "))
    }
    facts.append(checks)
    facts.append(DetectionFact(label: "Agent rules", value: r.hasAgentsFile ? "AGENTS.md or CLAUDE.md present" : "no AGENTS.md — an onboarding card will write one", warn: !r.hasAgentsFile))
    if r.hasPrivacyCheck { facts.append(DetectionFact(label: "Privacy check", value: "scripts/check-private.sh runs before any push")) }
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
    if e.cards > 0 { lines.append(e.cards == 1 ? "1 card on the board" : "\(e.cards) cards on the board") }
    if let v = e.vaultFolder { lines.append("Vault folder \(shortFolder(v))") }
    if let r = e.vaultRepo { lines.append("Vault repo \(r)") }
    if let b = e.business { lines.append("Dispatcher business \(b)") }
    for r in e.repos { lines.append("Repo \(r), already served") }
    for (folder, id) in e.t3Projects.sorted(by: { $0.key < $1.key }) { lines.append("T3 project \(id) for \(shortFolder(folder))") }
    return lines
}

/// What locking the sheet adds; nothing already there is touched.
func willBeAdded(_ sheet: ProjectSheet, detected: [DetectedRepo] = []) -> [String] {
    let e = sheet.existing
    var lines: [String] = []
    if e.vaultFolder == nil { lines.append("Vault folder for \(sheet.name.isEmpty ? "the project" : sheet.name)") }
    if e.vaultRepo == nil { lines.append("Private vault repo (offered once)") }
    if e.business == nil { lines.append("Dispatcher business \(sheet.business), WIP \(sheet.wip)") }
    for r in sheet.repos where !e.repos.contains(r.github) {
        if r.createRemote { lines.append("PRIVATE GitHub repo \(r.github), then a push of \(r.baseBranch)") }
        lines.append("Repo \(r.github.isEmpty ? shortFolder(r.folder) : r.github) for the dispatcher (level C, no auto-merge)")
    }
    // One T3 project per folder: a folder holding several repos gets one for all of them.
    var t3Folders: [String] = []
    for r in sheet.repos where r.t3Project == nil {
        let f = t3Folder(for: r.folder, detected: detected)
        if e.t3Projects[f] == nil, e.t3Projects[r.folder] == nil, !t3Folders.contains(f) { t3Folders.append(f) }
    }
    for f in t3Folders { lines.append("T3 project for \(shortFolder(f))") }
    lines.append("Onboarding cards in To Do")
    lines.append("\"Project Overview\" note in the vault")
    return lines
}

/// The base branch a push step pushes: the sheet's for that repo.
func pushBranch(_ repo: String, _ sheet: ProjectSheet?) -> String {
    sheet?.repos.first { $0.github == repo }?.baseBranch ?? "main"
}

/// A checklist row's title: the exact action, with the repo named for the two that ask.
func setupStepTitle(_ kind: SetupStepKind, sheet: ProjectSheet?) -> String {
    switch kind {
    case .settings: "Save the project's settings: stages, environments, vault owner"
    case .vault: "Vault folder, and the offer of its private repo"
    case .createRemote(let repo): "Create the PRIVATE GitHub repo \(repo)"
    case .push(let repo): "Push \(pushBranch(repo, sheet)) to the PRIVATE repo \(repo)"
    case .t3Project(let folder): "Create the T3 project for \(shortFolder(folder))"
    case .dispatcher: "Register the business and its repos with the dispatcher"
    case .onboardingCards: "Add the onboarding cards to To Do"
    case .starterNote: "Write \"Project Overview\" in the vault"
    }
}

/// What a step waiting for his yes will do, in one line.
func setupApprovalNote(_ kind: SetupStepKind) -> String {
    switch kind {
    case .createRemote: "Runs gh repo create --private. Cherry Flow stops if GitHub does not say the repo is private."
    case .push(let repo): "Adds origin and pushes to the PRIVATE repo \(repo). When the repo has scripts/check-private.sh, it must pass first, on the branch pushed, and every earlier commit of that branch is checked against .private-words too (the first push sends the whole history)."
    default: "Waiting for your yes."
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
    case .createRemote(let repo): "Approve: create \(repo) (private)"
    case .push(let repo): "Approve: push to \(repo)"
    default: "Approve"
    }
}

/// A step waits for his yes.
func setupNeedsApproval(_ steps: [SetupStep]) -> Bool { steps.contains { $0.state == .needsApproval } }

/// The stages in their order, as words: "local, dev, prod".
func sheetStagesText(_ stages: Set<StageKind>) -> String {
    let on = StageKind.allCases.filter { stages.contains($0) }.map(\.rawValue)
    return on.isEmpty ? "no stages" : on.joined(separator: ", ")
}
