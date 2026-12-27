import Foundation
import Testing
@testable import CherryCore

// CF-233: The sample board's interviewer, researcher, refuter and planner replies follow the draft's language.
// S3 checks the interview questions, lock proposal, research notes and Check note; S4 checks the planned cards.

@Suite struct SampleFeatureLanguageTests {
    private let repo = "acme/storefront"
    private let startKinds: Set<String> = ["started"]
    private let turnKinds: Set<String> = ["question", "proposeLock"]

    private func makeDraft(project: String = "Storefront", language: OutputLanguage? = .ptBR) -> FeatureDraft {
        FeatureDraft(id: "sample-draft", project: project, description: "Saved carts across devices", at: noon, language: language)
    }

    private func answeredDraft(language: OutputLanguage?, project: String = "Storefront") -> FeatureDraft {
        var draft = makeDraft(project: project, language: language)
        for q in ["q1", "q2", "q3", "q4"] {
            draft.answers.append(FeatureAnswer(question: q, chosen: [], tookRecommendation: true, at: noon))
        }
        return draft
    }

    /// Runs the full sample interview in one language, collecting started, every question, each reopened question and the lock proposal.
    private func walkInterview(language: OutputLanguage?) throws -> (started: String, questions: [FeatureQuestion], reopened: [FeatureQuestion], proposal: DeliverableDraft) {
        var draft = makeDraft(language: language)
        guard case .started(let feature, let size) = SampleFeature.reply(.interviewer, draft: draft, expecting: startKinds, reopened: nil, repo: repo) else {
            Issue.record("expected .started"); throw CancellationError()
        }
        #expect(size == .small)
        draft.deliverable.feature = feature

        var questions: [FeatureQuestion] = []
        for _ in 0..<4 {
            guard case .question(let q) = SampleFeature.reply(.interviewer, draft: draft, expecting: turnKinds, reopened: nil, repo: repo) else {
                Issue.record("expected .question"); throw CancellationError()
            }
            questions.append(q)
            draft.answers.append(FeatureAnswer(question: q.id, chosen: [q.recommended.label], tookRecommendation: true, at: noon))
        }

        draft.revision = 7
        var reopened: [FeatureQuestion] = []
        for field: DeliverableField in [.promise, .scenarios, .runsIn, .outOfScope] {
            guard case .question(let q) = SampleFeature.reply(.interviewer, draft: draft, expecting: turnKinds, reopened: field, repo: repo) else {
                Issue.record("expected reopened .question for \(field)"); throw CancellationError()
            }
            reopened.append(q)
        }

        guard case .proposeLock(let proposal) = SampleFeature.reply(.interviewer, draft: draft, expecting: turnKinds, reopened: nil, repo: repo) else {
            Issue.record("expected .proposeLock"); throw CancellationError()
        }
        return (feature, questions, reopened, proposal)
    }

    @Test("S3 sample interviewer, researcher and refuter speak PT-BR; runsIn keeps Production and Staging")
    func s3PTBR() throws {
        let pt = try walkInterview(language: .ptBR)
        let en = try walkInterview(language: .en)

        // AC2: started name is Portuguese and differs from English.
        #expect(pt.started != en.started)
        #expect(pt.started == "Carrinhos salvos")

        // AC2: every question (including after reopened) has Portuguese text, why and option labels, none equal to English,
        // except runsIn which keeps "Production" and "Staging".
        #expect(pt.questions.count == 4 && en.questions.count == 4)
        for (pq, eq) in zip(pt.questions, en.questions) {
            #expect(pq.id == eq.id)
            #expect(pq.field == eq.field)
            #expect(pq.multiSelect == eq.multiSelect)
            #expect(pq.text != eq.text, "\(pq.id) text is still English")
            #expect(pq.why != eq.why, "\(pq.id) why is still English")
            if let pc = pq.checked, let ec = eq.checked { #expect(pc != ec, "\(pq.id) checked is still English") }
            if pq.field == .runsIn {
                #expect(pq.recommended.label == "Production")
                #expect(pq.alternatives.map(\.label) == ["Staging"])
                #expect(pq.recommended.detail != eq.recommended.detail)
                #expect(pq.alternatives[0].detail != eq.alternatives[0].detail)
            } else {
                #expect(pq.recommended.label != eq.recommended.label, "\(pq.id) recommended label is still English")
                if !eq.recommended.detail.isEmpty { #expect(pq.recommended.detail != eq.recommended.detail) }
                #expect(pq.alternatives.count == eq.alternatives.count)
                for (pa, ea) in zip(pq.alternatives, eq.alternatives) {
                    #expect(pa.label != ea.label, "\(pq.id) alternative label is still English")
                    if !ea.detail.isEmpty { #expect(pa.detail != ea.detail) }
                }
            }
        }

        // Reopened questions also come back in PT-BR with the revision suffix.
        for (pq, eq) in zip(pt.reopened, en.reopened) {
            #expect(pq.id == eq.id && pq.id.hasSuffix("-again7"))
            #expect(pq.text != eq.text)
            #expect(pq.why != eq.why)
            if pq.field == .runsIn {
                #expect(pq.recommended.label == "Production")
                #expect(pq.alternatives.map(\.label) == ["Staging"])
            } else {
                #expect(pq.recommended.label != eq.recommended.label)
            }
        }

        // AC2: lock proposal's name, promise, scenarios and out-of-scope lines are Portuguese.
        #expect(pt.proposal.feature == pt.started)
        #expect(pt.proposal.name != en.proposal.name)
        #expect(pt.proposal.promise != en.proposal.promise)
        #expect(pt.proposal.runsIn == .production)
        #expect(pt.proposal.scenarios.map(\.id) == ["S1", "S2", "S3"])
        for (ps, es) in zip(pt.proposal.scenarios, en.proposal.scenarios) {
            #expect(ps.text != es.text, "\(ps.id) scenario is still English")
        }
        #expect(pt.proposal.outOfScope.count == en.proposal.outOfScope.count)
        for (po, eo) in zip(pt.proposal.outOfScope, en.proposal.outOfScope) {
            #expect(po != eo)
        }

        // Research notes are Portuguese.
        let ptDraft = answeredDraft(language: .ptBR), enDraft = answeredDraft(language: .en)
        guard case .research(let ptNotes) = SampleFeature.reply(.researcher, draft: ptDraft, expecting: ["research"], reopened: nil, repo: repo),
              case .research(let enNotes) = SampleFeature.reply(.researcher, draft: enDraft, expecting: ["research"], reopened: nil, repo: repo) else {
            Issue.record("expected .research"); return
        }
        #expect(ptNotes.count == enNotes.count && ptNotes.count == 3)
        for (pn, enN) in zip(ptNotes, enNotes) { #expect(pn.text != enN.text) }

        // Refuter finding is shown to Sergio as a Check note in PlanReviewView ("What the check changed"), so it is Portuguese too.
        var ptChecking = ptDraft, enChecking = enDraft
        ptChecking.deliverable = pt.proposal; enChecking.deliverable = en.proposal
        guard case .plan(let ptInitial) = SampleFeature.reply(.planner, draft: ptChecking, expecting: ["plan"], reopened: nil, repo: repo),
              case .plan(let enInitial) = SampleFeature.reply(.planner, draft: enChecking, expecting: ["plan"], reopened: nil, repo: repo) else {
            Issue.record("expected initial .plan"); return
        }
        ptChecking.plan = ptInitial; enChecking.plan = enInitial
        guard case .verdict(let ptVerdict) = SampleFeature.reply(.refuter, draft: ptChecking, expecting: ["verdict"], reopened: nil, repo: repo),
              case .verdict(let enVerdict) = SampleFeature.reply(.refuter, draft: enChecking, expecting: ["verdict"], reopened: nil, repo: repo) else {
            Issue.record("expected .verdict"); return
        }
        #expect(!ptVerdict.passed && ptVerdict.findings.count == 1)
        #expect(ptVerdict.findings[0].card == enVerdict.findings[0].card)
        #expect(ptVerdict.findings[0].problem.contains("S3"))
        #expect(ptVerdict.findings[0].problem != enVerdict.findings[0].problem)
    }

    @Test("S3 English sample replies stay byte-identical to before")
    func s3EnglishUnchanged() throws {
        // AC3: exact copies of the values SampleFeature returned before PT-BR support was added.
        let expectedQuestions: [FeatureQuestion] = [
            FeatureQuestion(id: "q1", text: "What does a saved cart promise?", why: "Every card is checked against this one sentence.", checked: "Read the cart code: carts live only in the browser today.", field: .promise,
                            recommended: .init(label: "Pick up the cart on any device", detail: "Signed-in shoppers find their cart where they left it"),
                            alternatives: [.init(label: "Keep the cart after closing the browser", detail: "Same device only"), .init(label: "Share a cart with a link", detail: "Someone else can open it")]),
            FeatureQuestion(id: "q2", text: "Which of these must work before you accept it?", why: "Each one becomes an end-to-end test.", field: .scenarios,
                            recommended: .init(label: "I add a product on my phone, open the shop on my laptop, I see it in the cart"),
                            alternatives: [.init(label: "I sign out and back in, I see the same cart"), .init(label: "A cart untouched for 30 days is empty when I come back")], multiSelect: true),
            FeatureQuestion(id: "q3", text: "Where should it run when it is done?", why: "The rollout card goes there.", checked: "config.json lists a staging environment for acme/storefront.", field: .runsIn,
                            recommended: .init(label: "Production", detail: "Shoppers get it"), alternatives: [.init(label: "Staging", detail: "Only you try it first")]),
            FeatureQuestion(id: "q4", text: "What is out of scope?", why: "So no card grows into it.", field: .outOfScope,
                            recommended: .init(label: "Carts of guests who never sign in"), alternatives: [.init(label: "Merging two carts"), .init(label: "Nothing")], multiSelect: true),
        ]
        let expectedProposal = DeliverableDraft(
            feature: "Saved carts", name: "Saved carts", promise: "Pick up the cart on any device",
            scenarios: [AcceptanceScenario(id: "S1", text: "I add a product on my phone, open the shop on my laptop, I see it in the cart"),
                        AcceptanceScenario(id: "S2", text: "I sign out and back in, I see the same cart"),
                        AcceptanceScenario(id: "S3", text: "A cart untouched for 30 days is empty when I come back")],
            runsIn: .production, outOfScope: ["Carts of guests who never sign in"]
        )
        let expectedResearch = [
            ResearchNote(text: "Keep the cart on the server keyed by the account, and merge the guest cart in at sign-in.", source: "web.dev, 2026-10"),
            ResearchNote(text: "Expire carts on a schedule rather than on read, or old carts reappear for a moment.", source: "Shopify engineering blog, 2026-06"),
            ResearchNote(text: "Whether prices in a saved cart update to today's: unconfirmed, ask the shop owner."),
        ]
        func expectedPlan(fixed: Bool, withFile: Bool = false) -> FeaturePlan {
            let context = withFile ? "## Context\n- From brief.pdf (attached): the parts about saved carts, in short.\n\n" : ""
            func card(_ n: Int, _ title: String, deps: [Int], scenarios: [String], e2e: Bool = false, rollout: Bool = false, size: FeatureSize = .medium, acs: [String]) -> CardDraft {
                let depends = deps.isEmpty ? "none" : deps.map { "D\($0) {{D\($0)}}" }.joined(separator: ", ")
                let desc = "Topic: Saved carts\nRepo: \(repo)\nType: feature\nDepends on: \(depends)\n\n## Goal\n\(title).\n\n" + context
                    + "## Acceptance criteria\n" + acs.map { "- \($0)" }.joined(separator: "\n")
                return CardDraft(ref: "D\(n)", title: "[Storefront] \(title)", repo: repo, desc: desc, dependsOn: deps.map { "D\($0)" }, scenarios: scenarios, isEndToEnd: e2e, isRollout: rollout, size: size, lookAlikes: ["SMPL0140", "SMPL0147"])
            }
            return FeaturePlan(cards: [
                card(1, "Keep the cart on the server", deps: [], scenarios: ["S1", "S2"], acs: ["A unit test saves and reads a cart by account", "The migration adds the carts table"]),
                card(2, "Load the saved cart at sign-in", deps: [1], scenarios: ["S1", "S2"], size: .small, acs: ["A test signs in on a second session and finds the cart"]),
                card(3, "Empty carts untouched for 30 days", deps: [1], scenarios: ["S3"], size: .small, acs: ["A test with a clock 31 days ahead finds the cart empty"]),
                card(4, "End-to-end tests for saved carts", deps: [1, 2, 3], scenarios: fixed ? ["S1", "S2", "S3"] : ["S1", "S2"], e2e: true, acs: ["Every scenario of the deliverable is an end-to-end test that passes in CI"]),
                card(5, "Saved carts in production", deps: [4], scenarios: [], rollout: true, size: .small, acs: ["The deploy log shows the release", "The carts table exists in production"]),
            ], research: [], checkChanges: [])
        }

        let en = try walkInterview(language: .en)
        let expectedReopened = expectedQuestions.map { q -> FeatureQuestion in
            var copy = q
            copy.id += "-again7"
            return copy
        }
        #expect(en.started == "Saved carts")
        #expect(en.questions == expectedQuestions)
        #expect(en.reopened == expectedReopened)
        #expect(en.proposal == expectedProposal)

        var draft = answeredDraft(language: .en)
        draft.deliverable = expectedProposal
        #expect(SampleFeature.reply(.researcher, draft: draft, expecting: ["research"], reopened: nil, repo: repo) == .research(expectedResearch))

        // CF-586: the sample plan also carries an invented user flow; the cards stay as before.
        func planned(_ d: FeatureDraft) -> FeaturePlan? {
            guard case var .plan(p) = SampleFeature.reply(.planner, draft: d, expecting: ["plan"], reopened: nil, repo: repo) else { return nil }
            let flow = p.userFlow
            #expect(flow?.validate() == [] && flow?.nodes.count == 5 && flow?.nodes.filter { $0.kind == .gateway }.count == 1)
            p.userFlow = nil
            return p
        }
        let initial = expectedPlan(fixed: false)
        #expect(planned(draft) == initial)

        draft.plan = initial
        #expect(SampleFeature.reply(.refuter, draft: draft, expecting: ["verdict"], reopened: nil, repo: repo)
                == .verdict(RefuterVerdict(passed: false, findings: [.init(card: "D4", problem: "S3 is not turned into an end-to-end test")])))

        let fixed = expectedPlan(fixed: true)
        #expect(planned(draft) == fixed)

        draft.plan = fixed
        #expect(SampleFeature.reply(.refuter, draft: draft, expecting: ["verdict"], reopened: nil, repo: repo)
                == .verdict(RefuterVerdict(passed: true, findings: [])))

        var withFile = answeredDraft(language: .en)
        withFile.deliverable = expectedProposal
        withFile.files = [FeatureFile(name: "brief.pdf", path: "/tmp/brief.pdf", bytes: 10, addedAt: noon)]
        #expect(planned(withFile) == expectedPlan(fixed: false, withFile: true))
    }

    @Test("S4 sample plan cards speak PT-BR with English contract labels and identical structure")
    func s4PTBRPlan() throws {
        var ptDraft = makeDraft(project: "Loja", language: .ptBR)
        var enDraft = makeDraft(project: "Loja", language: .en)

        // Lock with a custom Portuguese feature name to verify Topic: follows the draft's locked name.
        guard case .proposeLock(var ptLocked) = SampleFeature.reply(.interviewer, draft: answeredDraft(language: .ptBR, project: "Loja"), expecting: turnKinds, reopened: nil, repo: repo),
              case .proposeLock(let enLocked) = SampleFeature.reply(.interviewer, draft: answeredDraft(language: .en, project: "Loja"), expecting: turnKinds, reopened: nil, repo: repo) else {
            Issue.record("expected .proposeLock"); return
        }
        ptLocked.feature = "Carrinhos na nuvem"
        ptDraft.deliverable = ptLocked
        enDraft.deliverable = enLocked
        ptDraft.files = [FeatureFile(name: "resumo.pdf", path: "/tmp/resumo.pdf", bytes: 10, addedAt: noon)]
        enDraft.files = [FeatureFile(name: "resumo.pdf", path: "/tmp/resumo.pdf", bytes: 10, addedAt: noon)]

        // Initial plan, then fixed plan (after refuter round).
        guard case .plan(let ptInitial) = SampleFeature.reply(.planner, draft: ptDraft, expecting: ["plan"], reopened: nil, repo: repo),
              case .plan(let enInitial) = SampleFeature.reply(.planner, draft: enDraft, expecting: ["plan"], reopened: nil, repo: repo) else {
            Issue.record("expected initial .plan"); return
        }
        ptDraft.plan = ptInitial; enDraft.plan = enInitial
        guard case .plan(let ptFixed) = SampleFeature.reply(.planner, draft: ptDraft, expecting: ["plan"], reopened: nil, repo: repo),
              case .plan(let enFixed) = SampleFeature.reply(.planner, draft: enDraft, expecting: ["plan"], reopened: nil, repo: repo) else {
            Issue.record("expected fixed .plan"); return
        }

        // AC5: structure (refs, dependsOn, scenarios, isEndToEnd, isRollout, size) is identical in both languages for initial and fixed plans.
        for (ptPlan, enPlan) in [(ptInitial, enInitial), (ptFixed, enFixed)] {
            #expect(ptPlan.cards.count == enPlan.cards.count && ptPlan.cards.count == 5)
            for (pc, ec) in zip(ptPlan.cards, enPlan.cards) {
                #expect(pc.ref == ec.ref)
                #expect(pc.dependsOn == ec.dependsOn)
                #expect(pc.scenarios == ec.scenarios)
                #expect(pc.isEndToEnd == ec.isEndToEnd)
                #expect(pc.isRollout == ec.isRollout)
                #expect(pc.size == ec.size)
            }
        }

        // AC4: titles keep [<project>] prefix and read in Portuguese after it; contract labels parse cleanly; Topic: equals draft.deliverable.feature;
        // ## Acceptance criteria and ## Context stay English; FeaturePlanChecks finds no blocking problem in the fixed plan.
        let ids = Dictionary(uniqueKeysWithValues: ptFixed.cards.enumerated().map { ($0.element.ref, "CF-\(501 + $0.offset)") })
        for (pc, ec) in zip(ptFixed.cards, enFixed.cards) {
            #expect(pc.title.hasPrefix("[Loja] "))
            #expect(parseTitle(pc.title).project == "Loja")
            #expect(pc.title != ec.title, "\(pc.ref) title is still English")

            #expect(topic(desc: pc.desc, labels: []) == "Carrinhos na nuvem")
            #expect(repoLine(pc.desc) == repo)
            let resolved = resolve(desc: pc.desc, ids: ids)
            #expect(dependencies(resolved) == pc.dependsOn.compactMap { ids[$0] })
            #expect(pc.desc.contains("## Goal\n"))
            #expect(pc.desc.contains("## Context\n"))
            #expect(pc.desc.contains("## Acceptance criteria\n"))
            #expect(pc.desc != ec.desc)
        }

        // Also check default feature name (when draft.deliverable.feature is empty).
        let defaultPtDraft = makeDraft(project: "Storefront", language: .ptBR)
        guard case .plan(let defaultPlan) = SampleFeature.reply(.planner, draft: defaultPtDraft, expecting: ["plan"], reopened: nil, repo: repo) else {
            Issue.record("expected default .plan"); return
        }
        for c in defaultPlan.cards { #expect(topic(desc: c.desc, labels: []) == "Carrinhos salvos") }

        // AC4: FeaturePlanChecks finds no blocking problem (and no problem at all) in the fixed PT-BR plan.
        let problems = checkPlan(ptFixed, deliverable: ptDraft.deliverable, project: "Loja", repos: [repo], existing: [])
        #expect(blockingProblems(problems) == [])
        #expect(problems == [])
    }

    @Test("AC6 draft with nil language gets English replies; draft keeps its own language")
    func nilLanguageGetsEnglish() throws {
        var nilDraft = makeDraft(language: nil)
        var enDraft = makeDraft(language: .en)
        #expect(nilDraft.outputLanguage == .en)

        #expect(SampleFeature.reply(.interviewer, draft: nilDraft, expecting: startKinds, reopened: nil, repo: repo)
                == SampleFeature.reply(.interviewer, draft: enDraft, expecting: startKinds, reopened: nil, repo: repo))
        #expect(SampleFeature.reply(.interviewer, draft: nilDraft, expecting: turnKinds, reopened: nil, repo: repo)
                == SampleFeature.reply(.interviewer, draft: enDraft, expecting: turnKinds, reopened: nil, repo: repo))

        let nilDone = answeredDraft(language: nil), enDone = answeredDraft(language: .en)
        #expect(SampleFeature.reply(.interviewer, draft: nilDone, expecting: turnKinds, reopened: nil, repo: repo)
                == SampleFeature.reply(.interviewer, draft: enDone, expecting: turnKinds, reopened: nil, repo: repo))
        #expect(SampleFeature.reply(.researcher, draft: nilDone, expecting: ["research"], reopened: nil, repo: repo)
                == SampleFeature.reply(.researcher, draft: enDone, expecting: ["research"], reopened: nil, repo: repo))
        #expect(SampleFeature.reply(.planner, draft: nilDone, expecting: ["plan"], reopened: nil, repo: repo)
                == SampleFeature.reply(.planner, draft: enDone, expecting: ["plan"], reopened: nil, repo: repo))

        guard case .plan(let nilPlan) = SampleFeature.reply(.planner, draft: nilDone, expecting: ["plan"], reopened: nil, repo: repo),
              case .plan(let enPlan) = SampleFeature.reply(.planner, draft: enDone, expecting: ["plan"], reopened: nil, repo: repo) else {
            Issue.record("expected .plan"); return
        }
        nilDraft.plan = nilPlan; enDraft.plan = enPlan
        #expect(SampleFeature.reply(.refuter, draft: nilDraft, expecting: ["verdict"], reopened: nil, repo: repo)
                == SampleFeature.reply(.refuter, draft: enDraft, expecting: ["verdict"], reopened: nil, repo: repo))

        // Scope 5: two drafts with different saved languages keep their own language side by side.
        let ptReply = SampleFeature.reply(.interviewer, draft: makeDraft(language: .ptBR), expecting: startKinds, reopened: nil, repo: repo)
        let enReply = SampleFeature.reply(.interviewer, draft: makeDraft(language: .en), expecting: startKinds, reopened: nil, repo: repo)
        #expect(ptReply != enReply)
    }

    @Test("CF-591 with stages on the sample plan has no rollout card, so Create is not blocked") func stagedSamplePlanHasNoRollout() {
        var d = FeatureDraft(id: "f", project: "Storefront", description: "Saved carts", at: noon, language: .en)
        d.deliverable.scenarios = [AcceptanceScenario(id: "S1", text: "I see my cart on another device")]
        guard case .plan(let plain) = SampleFeature.reply(.planner, draft: d, expecting: ["plan"], reopened: nil, repo: "acme/storefront") else {
            Issue.record("no plan"); return
        }
        #expect(plain.cards.contains { $0.isRollout })
        d.deliverable.stages = [StageChoice(kind: .local, on: true), StageChoice(kind: .dev, on: false, reason: "none"), StageChoice(kind: .prod, on: true)]
        guard case .plan(let staged) = SampleFeature.reply(.planner, draft: d, expecting: ["plan"], reopened: nil, repo: "acme/storefront") else {
            Issue.record("no plan"); return
        }
        #expect(!staged.cards.contains { $0.isRollout })
        #expect(staged.cards.contains { $0.isEndToEnd })
        #expect(staged.userFlow != nil)
    }
}
