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
}
