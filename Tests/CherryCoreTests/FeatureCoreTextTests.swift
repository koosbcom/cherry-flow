import Foundation
import Testing
@testable import CherryCore

// CF-224: the text CherryCore builds for New feature and the plan review goes through coreText, table Feature.
// A hook that prefixes every value with "PT:" stands in for pt-BR; each shown string must start with it.
// Never CoreText.install: suites run in parallel, so the hook is scoped with withCoreText.

@Suite struct FeatureCoreTextTests {
    static let pt: CoreTextHook = { key, table in table == "Feature" ? "PT:" + key : key }

    func translated(_ texts: [String]) {
        #expect(!texts.isEmpty)
        for t in texts { #expect(t.hasPrefix("PT:"), "\(t)") }
    }

    // MARK: FeatureStart.swift

    @Test("CF-224 draftStatus: every phase and every age") func draftRows() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func draft(_ phase: FeaturePhase, minutes: Double) -> FeatureDraft {
            var d = FeatureDraft(project: "Shop", description: "Saved carts", at: now)
            d.phase = phase
            d.touchedAt = now.addingTimeInterval(-minutes * 60)
            return d
        }
        let rows = withCoreText(Self.pt) {
            [draft(.deliverable, minutes: 0), draft(.research, minutes: 5), draft(.review, minutes: 180), draft(.created, minutes: 60 * 50)]
                .map { draftStatus($0, now: now) }
        }
        // "stage · age": both halves are translated.
        translated(rows.flatMap { $0.components(separatedBy: " · ") })
        #expect(rows[2] == "PT:Ready to review · PT:3h ago")
    }

    // MARK: FeatureProgress.swift

    @Test("CF-224 planChecklist: every step title, with and without a round") func checklist() {
        let rows = withCoreText(Self.pt) {
            planChecklist(phase: .check, current: .check, working: true, failed: false, round: 0)
                + planChecklist(phase: .check, current: .check, working: true, failed: false, round: 2)
        }
        translated(rows.map(\.title))
        #expect(rows.map(\.title).contains("PT:Checking the plan (round 2)"))
    }

    @Test("CF-224 estimateSentence: every part") func estimate() {
        func e(_ sample: Int, low: Bool) -> FeatureEstimate {
            FeatureEstimate(total: Range85(p50: 6 * 3600, p85: 9 * 3600), agents: 3600, you: 3600, perCard: [:], criticalPath: [], sample: sample, lowConfidence: low)
        }
        let lines = withCoreText(Self.pt) { [estimateSentence(e(1, low: true)), estimateSentence(e(14, low: false))] }
        translated(lines.flatMap { $0.components(separatedBy: " · ") })
    }

    // MARK: Stages.swift

    @Test("CF-224 shownStagesText translates; stagesText stays English for prompts") func stages() {
        let none = [StageChoice(kind: .local, on: false), StageChoice(kind: .prod, on: false, reason: "no prod yet")]
        let some = [StageChoice(kind: .local, on: true), StageChoice(kind: .dev, on: false, environment: "staging")]
        let shown = withCoreText(Self.pt) { [shownStagesText(none), shownStagesText(some)] }
        translated(shown)
        #expect(shown[1] == "PT:local · off: dev (staging): PT:not chosen")
        let prompt = withCoreText(Self.pt) { stagesText(some) }
        #expect(prompt == "local · off: dev (staging): not chosen")
    }

    // MARK: FeaturePlanChecks.swift

    let deliverable = DeliverableDraft(feature: "Saved carts", name: "Saved carts", promise: "Carts survive a restart",
                                       scenarios: [AcceptanceScenario(id: "S1", text: "I add a book, restart, I see it"),
                                                   AcceptanceScenario(id: "S2", text: "I empty the cart, restart, it is empty")])

    func card(_ ref: String, repo: String = "acme/shop-api", deps: [String] = [], depsLine: String? = nil, scenarios: [String] = ["S1"],
              e2e: Bool = false, rollout: Bool = false, title: String? = nil, topic: String? = "Saved carts", repoLine: String? = nil,
              acs: [String]? = ["`swift test` passes"], extra: String = "", stage: StageKind? = nil) -> CardDraft {
        let line = depsLine ?? (deps.isEmpty ? "none" : deps.map { "\($0) {{\($0)}}" }.joined(separator: ", "))
        var lines: [String] = []
        if let topic { lines.append("Topic: \(topic)") }
        lines.append(repoLine ?? "Repo: \(repo)")
        if depsLine != "" { lines.append("Depends on: \(line)") }
        lines.append(extra)
        if let acs { lines.append("## Acceptance criteria\n" + acs.map { "- " + $0 }.joined(separator: "\n")) }
        return CardDraft(ref: ref, title: title ?? "[Shop] Card \(ref)", repo: repo, desc: lines.joined(separator: "\n"), dependsOn: deps,
                         scenarios: scenarios, isEndToEnd: e2e, isRollout: rollout, stage: stage)
    }

    func problems(_ cards: [CardDraft], stages: [StageChoice]? = nil) -> [String] {
        var d = deliverable
        d.stages = stages
        return withCoreText(Self.pt) {
            checkPlan(FeaturePlan(cards: cards), deliverable: d, project: "Shop", repos: ["acme/shop-api"], existing: ["CF-12"]).map(\.message)
        }
    }

    @Test("CF-224 every plan-check message goes through coreText") func planChecks() {
        var messages: [String] = []
        // Per card: refs, title, Repo:, repos, sections, Topic:, size, dependencies, people in the criteria.
        messages += problems([
            card("X1"), card("X1"),
            card("D2", title: "Card D2", topic: nil, repoLine: "Repository: acme/shop-api", acs: nil),
            card("D3", repo: "acme/other", depsLine: "", topic: "Other feature", repoLine: "Repo: acme/shop-api"),
            card("D4", acs: ["Sergio signs off the copy", "QA checks the colours"], extra: String(repeating: "x", count: 8_100)),
            card("D5", deps: ["D9"], extra: "Uses {{D7}} and {{D6}}"),
            card("D6", deps: ["D5", "D1"], depsLine: "D2 {{D5}}, D3 CF-12"),
        ])
        // The whole plan, before step 8: no end-to-end or rollout card, a cycle, an unknown scenario.
        messages += problems([card("D1", deps: ["D2"], scenarios: ["S9"]), card("D2", deps: ["D1"])])
        messages += problems([card("D1"), card("D2", e2e: true), card("D3", e2e: true), card("D4", rollout: true), card("D5", rollout: true)])
        messages += problems([
            card("D1", deps: ["D2"], scenarios: ["S1"]),
            card("D2", scenarios: ["S1"], e2e: true, rollout: true),
            card("D3", scenarios: []),
        ])
        // Step 8: stage cards are Cherry Flow's.
        messages += problems([card("D1", scenarios: ["S1", "S2"]), card("D2", deps: ["D1"], scenarios: ["S1", "S2"], e2e: true), card("D3", rollout: true)],
                             stages: [StageChoice(kind: .prod, on: true)])
        translated(messages)

        // Every kind of message showed up at least once.
        let shown = Set(messages.map { $0.dropFirst(3).prefix(24) })
        for start in ["is not a ref like", "More than one card is", "This acceptance criterion", "May need a person", "Dependency cycle",
                      "The title must start", "The Repo: line names", "It needs a Repo: line", "is not one of Shop", "It needs an ## Accept",
                      "It needs a Depends on", "The Topic: line says", "It needs a Topic:", "The description is", "It depends on",
                      "names no card of this", "names a card this one", "The Depends on: line wr", "The Depends on: line do",
                      "The Depends on: line na", "Scenario S9", "No card but the end", "The plan needs exactly one end",
                      "Cherry Flow adds the stage", "The plan needs one stage", "The plan needs exactly one rollout",
                      "The rollout card must", "depends on the rollout", "The end-to-end card and", "The end-to-end card does not",
                      "The end-to-end card must"] {
            #expect(messages.contains { $0.contains(start) }, "no message with \(start) among \(shown.count)")
        }
    }

    @Test("CF-224 with no hook the plan checks read as before") func englishUnchanged() {
        let plain = checkPlan(FeaturePlan(cards: [card("D1"), card("D1")]), deliverable: deliverable, project: "Shop", repos: ["acme/shop-api"], existing: [])
        #expect(plain.map(\.message).contains("More than one card is D1."))
        #expect(plain.map(\.message).contains("The plan needs exactly one end-to-end card; it has 0."))
    }
}
