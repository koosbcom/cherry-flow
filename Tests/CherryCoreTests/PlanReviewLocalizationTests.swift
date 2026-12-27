import Foundation
import Testing

// CF-588: the plan review reads its text from Feature.xcstrings, in English and pt-BR.
// The helpers come from LocalizationCatalogTests.swift; they read the sources as text, so this runs on Linux too.

@Suite struct PlanReviewLocalizationTests {
    static let file = "Sources/CherryFlow/PlanReviewView.swift"

    @Test("CF-588 every SwiftUI literal in the plan review names the bundle") func noBareLiterals() throws {
        #expect(unlocalizedLiterals(in: try sourceLines(Self.file)) == [])
    }

    @Test("CF-588 every English sentence in the plan review is translated") func noBareSentences() throws {
        #expect(untranslatedSentences(in: try sourceLines(Self.file), allow: "Feature") == [])
    }
}
