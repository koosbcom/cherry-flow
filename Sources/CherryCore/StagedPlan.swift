import Foundation

// Step 8, Part E (R176–R177): Cherry Flow, not the planner, adds the stage cards and, with a local stage, the promote cards and
// the `Base: feature/<slug>` lines, from fixed templates. So their contract is always the one the dispatcher reads, and a
// restart after a fix can make fresh stage cards without a helper.

/// The plan with its stage and promote cards, added after the planner's cards. Cards added before are replaced, so calling it
/// again gives the same plan. A draft from before step 8 (no stages) comes back unchanged.
public func withStages(_ plan: FeaturePlan, deliverable d: DeliverableDraft, project: String, settings: ProjectSettings?) -> FeaturePlan {
    guard let choices = d.stages else { return plan }
    let on = Set(choices.filter(\.on).map(\.kind)), branch = featureBranch(d.feature)
    var out = plan
    out.cards = plan.cards.filter { $0.stage == nil && $0.promotes == nil }.map { c in
        var c = c
        c.desc = settingBase(c.desc, to: on.contains(.local) ? branch : nil)
        return c
    }
    let planner = out.cards
    guard !on.isEmpty else { return out }
    var next = (planner.compactMap { Int($0.ref.dropFirst()) }.max() ?? 0) + 1
    func ref() -> String { defer { next += 1 }; return "D\(next)" }
    let repos = Array(Set(planner.map(\.repo))).sorted()
    let main = repos.max { a, b in
        let ca = planner.filter { $0.repo == a }.count, cb = planner.filter { $0.repo == b }.count
        return ca != cb ? ca < cb : a > b
    } ?? ""
    let e2e = planner.first(where: \.isEndToEnd).map { [$0.ref] } ?? planner.map(\.ref)
    let env = Dictionary(uniqueKeysWithValues: defaultStageChoices(settings).map { ($0.kind, $0.environment) })
    let names = Dictionary(uniqueKeysWithValues: choices.map { ($0.kind, $0.environment ?? env[$0.kind] ?? nil) })
    var before = e2e

    if on.contains(.local) {
        let local = stageCard(.local, ref: ref(), deps: before, d: d, project: project, main: main, repos: repos, branch: branch, environment: nil, url: nil)
        out.cards.append(local)
        let promotes = repos.map { repo in promoteCard(ref: ref(), repo: repo, deps: [local.ref], d: d, project: project, branch: branch) }
        out.cards += promotes
        before = promotes.map(\.ref)
    }
    for kind in [StageKind.dev, .prod] where on.contains(kind) {
        let url = kind == .dev ? settings?.devURL : settings?.prodURL
        let card = stageCard(kind, ref: ref(), deps: before, d: d, project: project, main: main, repos: repos, branch: nil, environment: names[kind] ?? nil, url: url)
        out.cards.append(card)
        before = [card.ref]
    }
    return out
}

/// Puts `Base: <branch>` right after the `Repo:` line, or takes it away (nil). Only a feature-branch Base is ever touched.
func settingBase(_ desc: String, to branch: String?) -> String {
    var lines = desc.components(separatedBy: "\n").filter { $0.firstMatch(of: /^Base:\s*feature\//) == nil }
    if let branch, let i = lines.firstIndex(where: { $0.hasPrefix("Repo:") }) { lines.insert("Base: \(branch)", at: i + 1) }
    return lines.joined(separator: "\n")
}

private func dependsLine(_ deps: [String]) -> String { deps.map { "\($0) {{\($0)}}" }.joined(separator: ", ") }

private func stageCard(_ kind: StageKind, ref: String, deps: [String], d: DeliverableDraft, project: String, main: String, repos: [String],
                       branch: String?, environment: String?, url: String?) -> CardDraft {
    let scenarios = d.scenarios.map { "- \($0.id): \($0.text)" }.joined(separator: "\n")
    let place: String, goal: String, rules: String
    switch kind {
    case .local:
        place = "on the Mac"
        goal = "Run the feature \(d.feature) on the Mac from the `\(branch ?? "")` branch of every repo below, together, and show that each scenario works."
        rules = """
        - Make a worktree of each repo at the head of `\(branch ?? "")` (never touch another worker's worktree), install and start the services as each repo's AGENTS.md or README says, with local data only.
        - Change nothing on GitHub: no pushes, no PRs, no merges.
        """
    case .dev:
        place = "on \(environment ?? "dev")"
        goal = "Show that the feature \(d.feature) works on \(environment ?? "dev")\(url.map { " (\($0))" } ?? ""), with what the merged code put there."
        rules = """
        - Record what \(environment ?? "dev") runs for each repo. Where a merge starts the deploy, wait for it and record that; where nothing deploys by itself, deploy the application code yourself.
        - No database migrations, Terraform apply, secrets, IAM or feature-flag changes: end with `RESULT: QUESTION` if one is needed.
        """
    case .prod:
        place = "in \(environment ?? "production")"
        goal = "Ship the feature \(d.feature) to \(environment ?? "production")\(url.map { " (\($0))" } ?? "") and show that each scenario works there."
        rules = """
        - Deploy exactly the commits in the `Approved pins:` lines of the answer that approved the dev stage, or of the local stage when there is no dev stage. If what you would deploy differs, end with `RESULT: BLOCKED decision: pins differ`.
        - Before deploying, write the version that runs now in a `Rollback:` line.
        - Application code only. Database migrations, Terraform apply, secrets, IAM and feature-flag changes end with `RESULT: QUESTION`.
        """
    }
    var lines = ["Topic: \(d.feature)", "Stage: \(kind.rawValue)", "Repo: \(main)", "Repos: \(repos.joined(separator: ", "))"]
    if let branch { lines.append("Branch: \(branch)") }
    lines.append("Depends on: \(dependsLine(deps))")
    let desc = lines.joined(separator: "\n") + """


    ## Goal
    \(goal)

    ## Scenarios
    \(scenarios.isEmpty ? "- (none written)" : scenarios)

    ## How
    \(rules)
    - Before your RESULT line, write a `CARD NOTE:` block with the lines below, then end with `RESULT: STAGE READY`. The dispatcher asks for approval from that note.

    ## Acceptance criteria
    - [ ] AC1 The note has a `Link:` line and numbered `Steps:` to try the feature \(place).
    - [ ] AC2 The note has one `Pinned: <owner/repo>@<sha>` line for each repo in `Repos:`, the commits that ran.
    - [ ] AC3 The note has one `Evidence:` line per scenario: what was done and what was seen (a log line, an HTTP response or a screenshot path).\(kind == .prod ? "\n- [ ] AC4 The note has the `Rollback:` line written before the deploy." : "")
    """
    return CardDraft(ref: ref, title: "[\(project)] \(d.feature): \(kind.rawValue) stage", repo: main, desc: desc, dependsOn: deps, size: .small, stage: kind)
}

private func promoteCard(ref: String, repo: String, deps: [String], d: DeliverableDraft, project: String, branch: String) -> CardDraft {
    let desc = """
    Topic: \(d.feature)
    Type: build
    Repo: \(repo)
    Promote: \(branch)
    Depends on: \(dependsLine(deps))

    ## Goal
    Bring the feature \(d.feature), approved on the Mac, into \(repo)'s base branch: one pull request from `\(branch)`, with nothing else in it.

    ## Acceptance criteria
    - [ ] AC1 One PR from `\(branch)` into the base branch, with no commits that are not on `\(branch)`.
    - [ ] AC2 Required checks green on the PR.
    - [ ] AC3 PR merged.
    """
    return CardDraft(ref: ref, title: "[\(project)] \(d.feature): promote \(repo)", repo: repo, desc: desc, dependsOn: deps, size: .small, promotes: branch)
}
