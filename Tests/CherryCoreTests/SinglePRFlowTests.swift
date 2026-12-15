import Foundation
import Testing
@testable import CherryCore

// CF-280: the single PR mode end to end, in CherryCore with a fake shell. It joins the pieces of CF-273 to CF-279: the lock,
// the staged plan, the one draft PR per repo, the prod card's approval and merge, a change request, and the mode off.
// The prod card's agent does not run here: its notes are fixed text in the format the prod card asks for.

/// Answers like `gh`, remembering which repos already have their single PR open.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    /// Each `gh pr edit`: the repo, the PR number and the body file's text, read while the file still exists.
    var edits: [(repo: String, number: String, body: String)] = []
    private var opened: Set<String> = []
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        switch Array(args.prefix(3)) {
        case ["gh", "pr", "list"]:
            let repo = value("--repo") ?? ""
            guard opened.contains(repo) else { return ok("[]") }
            return ok(#"[{"number":42,"url":"https://github.com/\#(repo)/pull/42","headRefOid":"\#(head)","isDraft":true}]"#)
        case ["gh", "repo", "view"]:
            return ok(#"{"defaultBranchRef":{"name":"main"}}"#)
        case ["gh", "pr", "create"]:
            let repo = value("--repo") ?? ""
            opened.insert(repo)
            return ok("Creating draft pull request\nhttps://github.com/\(repo)/pull/42\n")
        case ["gh", "pr", "edit"]:
            let body = value("--body-file").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
            edits.append((value("--repo") ?? "", args[3], body))
            return ok("https://github.com/\(value("--repo") ?? "")/pull/\(args[3])\n")
        case ["gh", "pr", "view"]:
            // The task PR's own commits, named after its number so a mix-up shows.
            let n = args[3]
            return ok(#"{"commits":[{"oid":"\#(n)00aaaaaaaaaaaa","messageHeadline":"test: tarefa \#(n) (red)"},{"oid":"\#(n)00bbbbbbbbbbbb","messageHeadline":"feat: tarefa \#(n)"}]}"#)
        default:
            return CommandResult(status: 1, out: "", err: "unexpected: \(args.joined(separator: " "))")
        }
    }
    func count(_ prefix: [String]) -> Int { commands.filter { $0.starts(with: prefix) }.count }
}
private func ok(_ out: String) -> CommandResult { CommandResult(status: 0, out: out, err: "") }

private let web = "acme/loja-web", api = "acme/loja-api"
private let feature = "Carrinho salvo"
private let branch = featureBranch(feature)
private let head = "c0ffee1234567890abcdef1234567890abcdef12"
private let mergeSHA = "badc0de234567890abcdef1234567890abcdef12"
private let settings = ProjectSettings(stages: [.local, .prod], prodName: "production")

/// A locked draft with the local and prod stages on.
private func draft(single: Bool?) -> DeliverableDraft {
    DeliverableDraft(feature: feature, name: "Carrinho salvo", promise: "O carrinho volta depois do login",
                     scenarios: [AcceptanceScenario(id: "S1", text: "Itens no carrinho continuam após sair e entrar")],
                     stages: StageKind.allCases.map { StageChoice(kind: $0, on: $0 != .dev, reason: $0 == .dev ? "sem dev" : nil) },
                     singlePR: single)
}

private func task(_ ref: String, _ repo: String, _ title: String) -> CardDraft {
    CardDraft(ref: ref, title: "[Exemplo] \(title)", repo: repo,
              desc: "Topic: \(feature)\nType: build\nRepo: \(repo)\nDepends on: none\n\n## Goal\n\(title)")
}

/// The planner's three tasks, two in the web repo and one in the api, with the stage cards Cherry Flow adds.
private func plan(single: Bool?) -> FeaturePlan {
    let planner = FeaturePlan(cards: [task("D1", web, "Tabela do carrinho"), task("D2", web, "Tela do carrinho"), task("D3", api, "Rota do carrinho")])
    return withStages(planner, deliverable: draft(single: single), project: "Exemplo", settings: settings)
}

private func seen(_ title: String, _ stage: CardStage) -> SeenCard { SeenCard(title: title, shortLink: title, stage: stage, started: true) }

/// The deliverable once the tasks are cards: CF-901 and CF-902 in the web repo, CF-903 in the api, CF-910 local, CF-911 prod.
private func deliverable(single: Bool?) -> Deliverable {
    var d = Deliverable(draft: draft(single: single), project: "Exemplo", rollout: nil, estimate: nil, at: noon,
                        stageCards: [.local: "CF-910", .prod: "CF-911"], settings: settings)
    d.cards = ["CF-901": seen("Tabela do carrinho", .done), "CF-902": seen("Tela do carrinho", .done),
               "CF-903": seen("Rota do carrinho", .done), "CF-910": seen("Local", .moving), "CF-911": seen("Produção", .resting)]
    return d
}
private let repos = ["CF-901": web, "CF-902": web, "CF-903": api, "CF-910": web, "CF-911": web]

/// An invented dispatcher state: CF-902 finished first after one round, CF-901 next after two with a finding fixed.
private func dispatcher() -> DispatcherData {
    DispatcherData(cards: [
        "CF-901": CardState(shortLink: "CF-901", repo: web, phase: .done, doneAt: ago(10), pr: URL(string: "https://github.com/\(web)/pull/7"),
                            reviews: 2, ledger: [LedgerFinding(id: "F1", text: "faltou índice", status: "fixed", round: 1)]),
        "CF-902": CardState(shortLink: "CF-902", repo: web, phase: .done, doneAt: ago(30), pr: URL(string: "https://github.com/\(web)/pull/9"), reviews: 1),
        "CF-903": CardState(shortLink: "CF-903", repo: api, phase: .done, doneAt: ago(20), pr: URL(string: "https://github.com/\(api)/pull/3"), reviews: 1),
        "CF-910": CardState(shortLink: "CF-910", repo: web, phase: .building),
    ])
}
private let verdicts = ["CF-901": [TrelloComment(at: ago(11), text: "Dispatcher | Verifier PASS after round 2")],
                        "CF-902": [TrelloComment(at: ago(31), text: "Dispatcher | Verifier PASS")],
                        "CF-903": [TrelloComment(at: ago(21), text: "Dispatcher | Verifier PASS")]]

@Suite struct SinglePRFlowTests {
    @Test("S1 entrega nova trava com PR único ligado") func newDraftLocksSinglePROn() throws {
        // As the app starts a draft: the project's stages and the mode at its default.
        var f = FeatureDraft(project: "Exemplo", description: "Carrinho que sobrevive ao login", at: noon)
        f.deliverable.feature = feature
        f.deliverable.stages = defaultStageChoices(settings)
        f.deliverable.singlePR = singlePRByDefault
        f.lock(now: noon)
        // Once locked the toggle is refused: the value at the lock counts.
        let changed = f.setSinglePR(false, now: noon)
        #expect(!changed)
        let d = Deliverable(draft: f.deliverable, project: f.project, rollout: nil, estimate: nil, at: noon,
                            stageCards: [.local: "CF-910", .prod: "CF-911"], settings: settings)
        #expect(singlePRByDefault)
        #expect(d.isSinglePR)
        #expect(singlePRModeShown(d.isSinglePR) == "Single PR: on")

        // The saved deliverable keeps the mode; one written before the mode existed loads with it off.
        let data = try JSONEncoder().encode(d)
        #expect(try JSONDecoder().decode(Deliverable.self, from: data).isSinglePR)
        var old = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["singlePR"] = nil; old["singlePRs"] = nil
        let legacy = try JSONDecoder().decode(Deliverable.self, from: try JSONSerialization.data(withJSONObject: old))
        #expect(legacy.singlePR == nil)
        #expect(!legacy.isSinglePR)
        #expect(legacy.singlePRs.isEmpty)
        #expect(singlePRModeShown(legacy.isSinglePR) == "Single PR: off")
        // A draft saved before the mode existed locks into a deliverable with it off too.
        var oldDraft = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(f.deliverable)) as? [String: Any])
        oldDraft["singlePR"] = nil
        let legacyDraft = try JSONDecoder().decode(DeliverableDraft.self, from: try JSONSerialization.data(withJSONObject: oldDraft))
        #expect(!Deliverable(draft: legacyDraft, project: "Exemplo", rollout: nil, estimate: nil, at: noon).isSinglePR)
    }

    @Test("S2 duas tarefas, um PR aberto por repo, sem merge") func oneDraftPRPerRepoNoMerge() async throws {
        // Every planner card works on the feature branch; no promote card.
        let cards = plan(single: true).cards
        for c in cards where c.stage == nil { #expect(c.desc.contains("Base: \(branch)"), "\(c.ref)") }
        #expect(!cards.contains { $0.promotes != nil })

        var d = deliverable(single: true)
        let state = dispatcher()
        let done = Set(state.cards.filter { $0.value.phase == .done }.keys)
        let actions = singlePRStep(for: d, doneCards: done, seen: [], repos: repos)
        // Repos in name order; the stage cards never count as tasks.
        #expect(actions == [.ensure(repo: api), .updateBody(repo: api), .ensure(repo: web), .updateBody(repo: web)])

        let runner = FakeRunner()
        let sync = SinglePRSync()
        for case .updateBody(let repo) in actions {
            // Two tasks finishing one after the other: each syncs the repo through the app's queue. The first opens the
            // draft PR, the second uses the saved link; both rewrite its body.
            for _ in 0..<2 {
                let snapshot = d
                let url = try await sync.run(repo: repo) {
                    try await singlePRSyncRepo(snapshot, repo: repo, branch: branch, dispatcher: state, titles: [:], comments: verdicts, runner: runner)
                }
                for result in singlePRResults(.success(url)) {
                    let problem = recordSinglePR(&d, repo: repo, result: result)
                    #expect(problem == nil)
                }
            }
            // Asked to ensure again, it finds the open PR and creates nothing.
            let again = try singlePREnsure(repo: repo, branch: branch, feature: d.feature, body: "", runner: runner)
            #expect(again == d.singlePRs[repo])
        }

        for repo in [web, api] {
            let creates = runner.commands.filter { $0.starts(with: ["gh", "pr", "create"]) && $0.contains(repo) }
            #expect(creates.count == 1, "\(repo)")
            #expect(creates.allSatisfy { $0.contains("--draft") && $0.contains(branch) })
            #expect(d.singlePRs[repo] == URL(string: "https://github.com/\(repo)/pull/42"))
            // Both syncs wrote the body to that same PR.
            #expect(runner.edits.filter { $0.repo == repo }.map(\.number) == ["42", "42"], "\(repo)")
        }
        #expect(runner.count(["gh", "pr", "create"]) == 2)
        #expect(!runner.commands.contains { $0.contains { $0.lowercased().contains("merge") } })
        #expect(!runner.commands.contains { $0.contains("ready") })

        // The body sent to the web PR, built by singlePRTasks, lists both tasks in the order they finished, each with its own
        // commits and review.
        let body = try #require(runner.edits.last { $0.repo == web }?.body)
        let first = try #require(body.range(of: "## CF-902: Tela do carrinho")), second = try #require(body.range(of: "## CF-901: Tabela do carrinho"))
        #expect(first.lowerBound < second.lowerBound)
        let s902 = String(body[first.lowerBound..<second.lowerBound]), s901 = String(body[second.lowerBound...])
        #expect(s902.contains("https://github.com/\(web)/pull/9") && s902.contains("`900aaaa` test: tarefa 9 (red)") && s902.contains("`900bbbb` feat: tarefa 9"))
        #expect(s902.contains("- Agent review: 1 round, verdict PASS"))
        #expect(s901.contains("https://github.com/\(web)/pull/7") && s901.contains("`700aaaa` test: tarefa 7 (red)") && s901.contains("`700bbbb` feat: tarefa 7"))
        #expect(s901.contains("- Agent review: 2 rounds, verdict PASS, 1 finding fixed"))
        #expect(!s902.contains("tarefa 7") && !s901.contains("tarefa 9"))
        #expect(!body.contains("CF-903") && !body.contains("CF-910") && !body.contains("CF-911"))
        #expect(body.hasSuffix("Merge only at the production rollout.\n"))
        let apiBody = try #require(runner.edits.last { $0.repo == api }?.body)
        #expect(apiBody.contains("## CF-903: Rota do carrinho") && apiBody.contains("`300aaaa` test: tarefa 3 (red)"))
        #expect(!apiBody.contains("CF-901") && !apiBody.contains("CF-902"))
    }

    @Test("S3 aprovar mergeia o head aprovado e faz deploy do merge commit") func approveMergesTheApprovedHead() throws {
        // The prod card asks for approval, then readies, merges only the approved head and deploys the merge commit.
        let prod = try #require(plan(single: true).cards.first { $0.stage == .prod })
        let text = prod.desc
        #expect(text.contains("Single PR: on"))
        #expect(text.contains("approve single PR"))
        // In order: ready, merge only the approved head, wait for the merge, check the merge commit, deploy that SHA.
        let steps = ["RESULT: BLOCKED decision: approve single PR", "`gh pr ready <n>`", "`gh pr merge <n> --merge --match-head-commit <sha>`",
                     "wait up to 60 min for `mergedAt`", "`mergeCommit`'s second parent must be the approved SHA",
                     "Write `Merged: <owner/repo>#<n>@<merge sha>`", "deploy exactly the merge SHA", "`Pinned: <owner/repo>@<merge sha>`"]
        var from = text.startIndex
        for step in steps {
            let found = try #require(text.range(of: step, range: from..<text.endIndex), "missing or out of order: \(step)")
            from = found.upperBound
        }
        // Prod waits for the local stage, never for a promote.
        let local = try #require(plan(single: true).cards.first { $0.stage == .local })
        #expect(prod.dependsOn == [local.ref])

        // The note the prod agent writes before asking.
        let ask = """
        CARD NOTE:
        Single PR: \(web)#42@\(head)
        PR link: https://github.com/\(web)/pull/42
        Checks: \(web): green
        Rules: \(web): dismiss stale on, last push approval off
        Task: CF-902 Tela do carrinho | commits: 900aaaa, 900bbbb | review: 1 round, PASS
        Task: CF-901 Tabela do carrinho | commits: 700aaaa, 700bbbb | review: 2 rounds, PASS
        """
        let choice = try #require(rolloutChoice(note: ask))
        #expect(choice.prs == [SinglePRRef(repo: web, number: 42, sha: head)])
        #expect(choice.canApprove)
        #expect(choice.approveAnswer == "approve \(web)@\(head)")
        #expect(singlePRApproveAnswer(try #require(parseSinglePRAsk(ask))) == "approve \(web)@\(head)")
        #expect(choice.link(for: choice.prs[0]) == URL(string: "https://github.com/\(web)/pull/42"))
        #expect(rolloutMerged(note: ask) == nil)

        // The note after the merge and the deploy.
        let after = """
        CARD NOTE:
        Merged: \(web)#42@\(mergeSHA)
        Rollback: \(web)@0123456789abcdef0123456789abcdef01234567
        Pinned: \(web)@\(mergeSHA)
        Link: https://exemplo.example.com
        """
        let merged = try #require(rolloutMerged(note: after))
        #expect(merged.merged == [SinglePRRef(repo: web, number: 42, sha: mergeSHA)])
        #expect(merged.pinned == ["\(web)@\(mergeSHA)"])
        #expect(rolloutMergedComplete(merged))
    }

    @Test("S4 pedir mudanças vira correção no mesmo PR e nova aprovação") func changesBecomeAFixInTheSamePR() throws {
        let answer = try #require(singlePRChangesAnswer("Mostrar o total\nno topo"))
        #expect(answer == "changes: Mostrar o total no topo")

        // A single PR deliverable shipped straight to prod, its prod card waiting on the approval.
        var d = Deliverable(id: "d-280", project: "Exemplo", feature: feature, name: "Carrinho salvo")
        d.singlePR = true
        d.stages = [Stage(kind: .prod, environment: "production", defaultEnvironment: true, card: "CF-911")]
        let board = [
            FeatureCard(id: "CF-901", project: "Exemplo", feature: feature, seen: seen("Tabela do carrinho", .done)),
            FeatureCard(id: "CF-911", project: "Exemplo", feature: feature, seen: seen("Produção", .needsYou)),
        ]
        let state = DispatcherData(cards: [
            "CF-901": CardState(shortLink: "CF-901", repo: web, phase: .done),
            "CF-911": CardState(shortLink: "CF-911", repo: web, phase: .asking, resumeTo: "building"),
        ])
        var book = DeliverableBook()
        let saved = book.save(d, board: board, dispatcher: state)
        #expect(saved)
        let asked = book.rejectStage("d-280", text: String(answer.dropFirst("changes: ".count)), stage: .prod, now: noon)
        #expect(asked)
        let rejected = book.deliverables[0]
        #expect(rejected.complaint?.text == "Mostrar o total no topo")

        // The fix card lands on the feature branch, so it goes into the same PR.
        let fix = settingBase("Topic: \(feature)\nType: build\nRepo: \(web)\nDepends on: none\n\n## Goal\nMostrar o total no topo",
                              to: stageFixBranch(rejected))
        #expect(fix.contains("Repo: \(web)\nBase: \(branch)\n"))

        // Once the fix is done, a fresh prod card waits for it and asks for approval again.
        var after = state
        after.cards["CF-920"] = CardState(shortLink: "CF-920", repo: web, phase: .done)
        _ = book.look(board + [FeatureCard(id: "CF-920", project: "Exemplo", feature: feature, seen: seen("Correção", .done))], dispatcher: after)
        #expect(book.deliverables[0].needsRestart)
        let restarted = restartCards(book.deliverables[0], fix: "CF-920", project: "Exemplo", settings: nil, repos: [web], main: web)
        let prod = try #require(restarted.first { $0.stage == .prod })
        #expect(restarted.count == 1)
        #expect(prod.dependsOn == ["CF-920"])
        #expect(prod.desc.contains("Depends on: X1 CF-920"))
        #expect(prod.desc.contains("Single PR: on"))
        #expect(prod.desc.contains("End `RESULT: BLOCKED decision: approve single PR`."))
        #expect(!restarted.contains { $0.promotes != nil })
    }

    @Test("S5 modo desligado segue o fluxo de hoje") func offKeepsTodaysFlow() throws {
        let cards = plan(single: false).cards
        // One promote card per repo, each from the feature branch, and no card in single PR mode.
        let promotes = cards.filter { $0.promotes != nil }
        #expect(promotes.map(\.repo).sorted() == [api, web].sorted())
        #expect(promotes.allSatisfy { $0.promotes == branch })
        #expect(!cards.contains { $0.desc.contains("Single PR: on") })
        let prod = try #require(cards.first { $0.stage == .prod })
        #expect(!prod.desc.contains("gh pr ready") && prod.desc.contains("Approved pins:"))
        #expect(Set(prod.dependsOn) == Set(promotes.map(\.ref)))
        // A draft from before the mode behaves the same.
        #expect(plan(single: nil) == plan(single: false))

        // No single PR work when tasks finish.
        let d = deliverable(single: false)
        #expect(!d.isSinglePR)
        #expect(singlePRStep(for: d, doneCards: ["CF-901", "CF-902", "CF-903"], seen: [], repos: repos).isEmpty)

        // A fix with no local stage goes to the base branch, without `Base:`.
        var prodOnly = Deliverable(project: "Exemplo", feature: feature, name: "Carrinho salvo")
        prodOnly.singlePR = false
        prodOnly.stages = [Stage(kind: .prod, card: "CF-911")]
        #expect(stageFixBranch(prodOnly) == nil)
        #expect(!settingBase("Topic: \(feature)\nRepo: \(web)\nDepends on: none", to: stageFixBranch(prodOnly)).contains("Base:"))
    }
}
