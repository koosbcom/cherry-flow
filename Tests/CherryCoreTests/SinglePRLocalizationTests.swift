import Foundation
import Testing
@testable import CherryCore

// CF-276: the single PR toggle on the deliverable panel and the mode line on the locked strip and the Deliverables screen
// read their text from SinglePR.xcstrings. CherryCore's part (SinglePRText.swift) goes through coreText, table SinglePR.

@Suite struct SinglePRLocalizationTests {
    static let files = ["Sources/CherryFlow/FeatureFlowView.swift", "Sources/CherryFlow/DeliverablesView.swift"]
    static let catalog = "Sources/CherryFlow/Resources/SinglePR.xcstrings"

    @Test("S1 painel mostra o modo PR único em pt-BR") func shownInPortuguese() throws {
        #expect(singlePRModeShown(true) == "Single PR: on")
        let pt = try catalogHook("pt-BR")
        #expect(withCoreText(pt) { singlePRModeShown(true) } == "PR único: ligado")
        #expect(withCoreText(pt) { singlePRExplanation() } != singlePRExplanation())
        #expect(singlePRExplanation() == "All tasks share one PR per repo; it is merged only at the production rollout.")
        let url = packageRoot.appendingPathComponent(Self.catalog)
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        #expect(try catalogStrings()["SinglePR"]?["probe"].flatMap { plainValue($0, "pt-BR") } == "Português (Brasil)")
    }

    @Test("S1 telas sem texto fora do catálogo") func noBareText() throws {
        for file in Self.files {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
            #expect(untranslatedSentences(in: lines, allow: "SinglePR") == [], "\(file)")
        }
    }

    @Test("S5 modo desligado mostrado") func offShown() throws {
        #expect(singlePRModeShown(false) == "Single PR: off")
        #expect(withCoreText(try catalogHook("pt-BR")) { singlePRModeShown(false) } == "PR único: desligado")
    }

    // CF-289: the switch shows on every unlocked draft; after the lock only when the field was set.
    @Test("S1 interruptor PR único aparece em todo rascunho destravado") func toggleOnEveryUnlockedDraft() {
        var d = FeatureDraft(id: "d1", project: "Storefront", description: "x", at: noon)
        #expect(singlePRToggleState(d) == false)
        d.deliverable.singlePR = true
        #expect(singlePRToggleState(d) == true)
        d.deliverable.singlePR = false
        #expect(singlePRToggleState(d) == false)
        var started = FeatureDraft(id: "d2", project: "Storefront", description: "x", at: noon)
        started.apply(.started(feature: "Carts", size: .medium), revision: started.revision, now: noon)
        #expect(singlePRToggleState(started) == false)
        started.lock(now: noon)
        #expect(singlePRToggleState(started) == nil)
        d.lock(now: noon)
        #expect(singlePRToggleState(d) == false)
    }

    @Test("S5 desligar antes do lock grava desligado") func offBeforeLock() {
        var on = FeatureDraft(id: "d1", project: "Storefront", description: "x", at: noon)
        applySinglePRDefault(&on)
        on.lock(now: noon)
        #expect(on.createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon).isSinglePR == true)
        var off = FeatureDraft(id: "d2", project: "Storefront", description: "x", at: noon)
        applySinglePRDefault(&off)
        let taken = off.setSinglePR(false, now: noon)
        #expect(taken)
        off.lock(now: noon)
        let made = off.createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon)
        #expect(made.isSinglePR == false && made.singlePR == false)
    }
    // CF-294: the locked strip shows the mode as text, not a mini switch.
    @Test("S5 faixa travada mostra PR único desligado") func stripShowsOff() throws {
        var d = FeatureDraft(id: "d1", project: "Storefront", description: "x", at: noon)
        applySinglePRDefault(&d)
        let taken = d.setSinglePR(false, now: noon)
        #expect(taken)
        d.lock(now: noon)
        #expect(singlePRStripText(d) == "Single PR: off")
        #expect(withCoreText(try catalogHook("pt-BR")) { singlePRStripText(d) } == "PR único: desligado")
        #expect(d.createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon).isSinglePR == false)
        var empty = FeatureDraft(id: "d2", project: "Storefront", description: "x", at: noon)
        empty.apply(.started(feature: "Carts", size: .medium), revision: empty.revision, now: noon)
        empty.lock(now: noon)
        #expect(singlePRStripText(empty) == nil)
    }

    @Test("S1 faixa travada mostra PR único ligado") func stripShowsOn() throws {
        var d = FeatureDraft(id: "d1", project: "Storefront", description: "x", at: noon)
        applySinglePRDefault(&d)
        d.deliverable.singlePR = true
        d.lock(now: noon)
        #expect(singlePRStripText(d) == "Single PR: on")
        #expect(withCoreText(try catalogHook("pt-BR")) { singlePRStripText(d) } == "PR único: ligado")
    }

    @Test("S5 faixa travada sem texto fora do catálogo") func stripNoBareText() throws {
        let lines = try sourceLines("Sources/CherryFlow/PlanReviewView.swift")
        let start = try #require(lines.firstIndex { $0.contains("private struct PinnedDeliverable") })
        let end = try #require(lines[start...].firstIndex { $0.contains("private func whole(") })
        let strip = Array(lines[start..<end])
        #expect(!strip.contains { $0.contains("Toggle(") })
        #expect(strip.contains { $0.contains("singlePRStripText(draft)") })
        #expect(unlocalizedLiterals(in: strip) == [])
        #expect(untranslatedSentences(in: strip, allow: "SinglePR") == [])
    }
}
