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
        // CF-275: in single PR mode every task goes on the feature branch, with or without a local stage.
        c.desc = settingBase(c.desc, to: on.contains(.local) || d.singlePR == true ? branch : nil)
        return c
    }
    let planner = out.cards
    guard !on.isEmpty else { return out }
    let repos = Array(Set(planner.map(\.repo))).sorted()
    let main = repos.max { a, b in
        let ca = planner.filter { $0.repo == a }.count, cb = planner.filter { $0.repo == b }.count
        return ca != cb ? ca < cb : a > b
    } ?? ""
    let e2e = planner.first(where: \.isEndToEnd).map { [$0.ref] } ?? planner.map(\.ref)
    out.cards += stageAndPromoteCards(d, project: project, settings: settings, repos: repos, main: main, after: e2e,
                                      firstRef: (planner.compactMap { Int($0.ref.dropFirst()) }.max() ?? 0) + 1)
    return out
}

/// R173: after a fix, fresh stage cards (and promote cards, with a local stage) for a running feature, waiting for the fix card.
/// Step 13: with no fix (he chose to test again from local after "pins differ"), the first stage card waits on nothing.
public func restartCards(_ d: Deliverable, fix: String?, project: String, settings: ProjectSettings?, repos: [String], main: String) -> [CardDraft] {
    let draft = DeliverableDraft(feature: d.feature, name: d.name, promise: d.promise, scenarios: d.scenarios,
                                 stages: d.stages.map { StageChoice(kind: $0.kind, on: $0.decided != .skipped, reason: $0.reason, environment: $0.environment) },
                                 singlePR: d.singlePR)
    return stageAndPromoteCards(draft, project: project, settings: settings, repos: repos.sorted(), main: main, after: fix.map { [$0] } ?? [], firstRef: 1)
}

/// The stage and promote cards for the chosen stages, in order, the first waiting for `after` (planned refs or existing ids).
func stageAndPromoteCards(_ d: DeliverableDraft, project: String, settings: ProjectSettings?, repos: [String], main: String, after: [String], firstRef: Int) -> [CardDraft] {
    guard let choices = d.stages else { return [] }
    let on = Set(choices.filter(\.on).map(\.kind)), branch = featureBranch(d.feature), single = d.singlePR == true
    var out: [CardDraft] = []
    var next = firstRef
    func ref() -> String { defer { next += 1 }; return "D\(next)" }
    let e2e = after
    let env = Dictionary(uniqueKeysWithValues: defaultStageChoices(settings).map { ($0.kind, $0.environment) })
    let names = Dictionary(uniqueKeysWithValues: choices.map { ($0.kind, $0.environment ?? env[$0.kind] ?? nil) })
    var before = e2e

    if on.contains(.local) {
        let local = stageCard(.local, ref: ref(), deps: before, d: d, project: project, main: main, repos: repos, branch: branch, environment: nil, url: nil)
        out.append(local)
        // CF-275: no promote in single PR mode; the prod stage merges the one PR per repo itself.
        if single {
            before = [local.ref]
        } else {
            let promotes = repos.map { repo in promoteCard(ref: ref(), repo: repo, deps: [local.ref], d: d, project: project, branch: branch) }
            out += promotes
            before = promotes.map(\.ref)
        }
    }
    // CF-275: in single PR mode prod waits for the local card, or the end-to-end card, never for dev.
    let prodAfter = before
    for kind in [StageKind.dev, .prod] where on.contains(kind) {
        let url = kind == .dev ? settings?.devURL : settings?.prodURL
        let card = stageCard(kind, ref: ref(), deps: single && kind == .prod ? prodAfter : before, d: d, project: project, main: main, repos: repos, branch: nil, environment: names[kind] ?? nil, url: url,
                             singlePR: single && kind == .prod ? branch : nil)
        out.append(card)
        before = [card.ref]
    }
    return out
}

/// Puts `Base: <branch>` right after the `Repo:` line, or takes it away (nil). Only a feature-branch Base is ever touched.
public func settingBase(_ desc: String, to branch: String?) -> String {
    var lines = desc.components(separatedBy: "\n").filter { $0.firstMatch(of: /^Base:\s*feature\//) == nil }
    if let branch, let i = lines.firstIndex(where: { $0.hasPrefix("Repo:") }) { lines.insert("Base: \(branch)", at: i + 1) }
    return lines.joined(separator: "\n")
}

/// `D4 {{D4}}` for a planned card, `X1 CF-20` for one that exists.
private func dependsLine(_ deps: [String]) -> String {
    if deps.isEmpty { return "none" }
    var n = 0
    return deps.map { d in d.wholeMatch(of: /D\d+/) != nil ? "\(d) {{\(d)}}" : { n += 1; return "X\(n) \(d)" }() }.joined(separator: ", ")
}

private func stageCard(_ kind: StageKind, ref: String, deps: [String], d: DeliverableDraft, project: String, main: String, repos: [String],
                       branch: String?, environment: String?, url: String?, singlePR: String? = nil) -> CardDraft {
    // CF-275: `cap` cuts each scenario's text, only when a single PR prod card would not fit in a card.
    func scenarioLines(_ cap: Int?) -> String {
        d.scenarios.map { s in
            let text = cap.map { s.text.count > $0 ? String(s.text.prefix($0 - 1)) + "…" : s.text } ?? s.text
            return "- \(s.id): \(text)"
        }.joined(separator: "\n") + (cap == nil ? "" : "\n- (Cut to fit the card; the end-to-end card has each scenario in full.)")
    }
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
    case .prod where singlePR != nil:
        let b = singlePR ?? ""
        place = "in \(environment ?? "production")"
        goal = "Merge each repo's approved single PR, deploy the merge commit \(place)\(url.map { " (\($0))" } ?? "") and show each scenario works."
        rules = """
        - First, before any push, per repo: `<base>` = `gh repo view --json defaultBranchRef`; `gh pr list --head \(b) --base <base> --state open` must list exactly one PR `<n>`, with `gh pr view <n> --json autoMergeRequest,isInMergeQueue` showing neither; else end `RESULT: BLOCKED decision: single PR changed`. Merge the base in (no rebase/force push), push, wait for checks. Conflict: `Conflict: <repo>: <files>`, end `RESULT: BLOCKED decision: single PR conflict`. Read-only: `Rules: <repo>: dismiss stale <on|off>, last push approval <on|off>`. Note: `Single PR: <owner/repo>#<n>@<head sha>`, `PR link: <url>`, `Checks: <repo>: <green|red>`, per task `Task: <card id> <title> | commits: <shas> | review: <summary>`. End `RESULT: BLOCKED decision: approve single PR`.
        - On `approve <owner/repo>@<sha>, …`, use only each `Single PR:` line's `<n>`; check every PR before merging any: `gh pr view <n> --json headRefOid,reviewDecision,statusCheckRollup,state,autoMergeRequest,isInMergeQueue,baseRefName`, and `mergeQueue.configuration.mergeMethod` (`gh api graphql`). base not `<base>`, head not approved, `CHANGES_REQUESTED`, failed check, queued/auto-merge, a queue method not `MERGE`: end `RESULT: BLOCKED decision: single PR changed`.
        - Per repo: `gh pr ready <n>`, `gh pr merge <n> --merge --match-head-commit <sha>`, wait up to 60 min for `mergedAt`. `mergeCommit`'s second parent must be the approved SHA. Write `Merged: <owner/repo>#<n>@<merge sha>`.
        - `--merge` only, never `--admin`, `--squash` or `--rebase`. On failure: merge no more, deploy nothing, end `RESULT: BLOCKED decision: single PR merge failed`.
        - Write `Rollback:`, deploy exactly the merge SHA, then `Pinned: <owner/repo>@<merge sha>`.
        - On `changes:` answers: merge nothing, end `RESULT: BLOCKED decision: changes requested`.
        - App code only; migrations, Terraform, secrets, IAM, flags: `RESULT: QUESTION`.
        """
    case .prod:
        place = "in \(environment ?? "production")"
        goal = "Ship the feature \(d.feature) to \(environment ?? "production")\(url.map { " (\($0))" } ?? "") and show that each scenario works there."
        rules = """
        - Deploy exactly the commits in the `Approved pins:` lines the dispatcher gives you: what was approved on the dev stage, or, after a local stage, the merge commits of its promote pull requests (they hold exactly what was approved locally). If what you would deploy differs, deploy nothing: write one `Would ship: <owner/repo>@<sha>` line per repo in the CARD NOTE and end with `RESULT: BLOCKED decision: pins differ`. Sergio then chooses in Cherry Flow.
        - Before deploying, write the version that runs now in a `Rollback:` line.
        - Application code only. Database migrations, Terraform apply, secrets, IAM and feature-flag changes end with `RESULT: QUESTION`.
        """
    }
    var lines = ["Topic: \(d.feature)", "Stage: \(kind.rawValue)", "Repo: \(main)", "Repos: \(repos.joined(separator: ", "))"]
    if let branch { lines.append("Branch: \(branch)") }
    if singlePR != nil { lines.append("Single PR: on") }
    lines.append("Depends on: \(dependsLine(deps))")
    func make(_ cap: Int?) -> String {
        let scenarios = scenarioLines(cap)
        return lines.joined(separator: "\n") + """


    ## Goal
    \(goal)

    ## Scenarios
    \(scenarios.isEmpty ? "- (none written)" : scenarios)

    ## How
    \(rules)
    \(singlePR != nil ? "- Only after the deploy, write a `CARD NOTE:` block with the lines below, end `RESULT: STAGE READY`." : "- Before your RESULT line, write a `CARD NOTE:` block with the lines below, then end with `RESULT: STAGE READY`. The dispatcher asks for approval from that note.")
    - Write each `Expect:` line before running anything. Proof is what you captured, never a paraphrase.

    ## Acceptance criteria
    - [ ] AC1 The note has a `Link:` line, then one `Needs:` line for each thing to have or do before trying (the line left out when nothing is needed), then numbered `Steps:` to try the feature \(place).
    - [ ] AC2 The note has one `Pinned: <owner/repo>@<sha>` line for each repo in `Repos:`, the commits that ran.
    - [ ] AC3 For each scenario, in order, the note has `Try: S1:`, `Expect: S1:` and `Proof: S1:` lines, then `Evidence: S1:` (what was done and what was seen). Proof is the command run with the first lines of its real output in a fenced block of at most 15 lines, screenshot followed by the expanded absolute path (starting with /Users/, no backticks or quotes, nothing after it) of a PNG under $HOME/Library/Application Support/Cherry Flow/proof/<card id>/, or none (<why>).\(kind == .prod ? "\n- [ ] AC4 The note has the `Rollback:` line written before the deploy." : "")
    """
    }
    var desc = make(nil)
    if singlePR != nil, !d.scenarios.isEmpty {
        // The card size `checkPlan` measures, with each placeholder filled by the longest id.
        func size(_ s: String) -> Int { s.replacing(/\{\{D\d+\}\}/) { _ in "CF-9999999" }.utf16.count }
        let limit = 8_000
        var cap = d.scenarios.map(\.text.count).max() ?? 0
        while size(desc) > limit, cap > 40 {
            cap = max(40, cap - (size(desc) - limit) / d.scenarios.count - 1)
            desc = make(cap)
        }
    }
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
