import Foundation
import Testing
@testable import CherryCore

// These tests never call CoreText.install: suites run in parallel, so they scope hooks with withCoreText.
@Suite struct CoreTextTests {
    static let ptBR: CoreTextHook = { key, _ in key == "%lld repos" ? "%lld repositórios" : key }

    @Test("CF-217 English with no hook") func englishWithoutHook() {
        #expect(coreText("%lld repos", table: "T", 3) == "3 repos")
        #expect(coreText("A project name can't hold [ or ].", table: "T") == "A project name can't hold [ or ].")
        #expect(coreText("%@ has %lld cards", table: "T", "Board", 12) == "Board has 12 cards")
    }

    @Test("CF-217 hook translates inside withCoreText") func hookTranslates() {
        let inside = withCoreText(Self.ptBR) { coreText("%lld repos", table: "T", 3) }
        #expect(inside == "3 repositórios")
    }

    @Test("CF-217 hook sees the table name") func hookSeesTable() {
        let seen = withCoreText({ key, table in table == "Watcher" ? "W:" + key : key }) {
            [coreText("%lld repos", table: "Watcher", 2), coreText("%lld repos", table: "Other", 2)]
        }
        #expect(seen == ["W:2 repos", "2 repos"])
    }

    @Test("CF-217 English again after withCoreText returns") func resetsAfterScope() {
        _ = withCoreText(Self.ptBR) { coreText("%lld repos", table: "T", 1) }
        #expect(coreText("%lld repos", table: "T", 3) == "3 repos")
    }

    @Test("CF-217 async withCoreText") func asyncScope() async {
        let inside = await withCoreText(Self.ptBR) { () async -> String in
            await Task.yield()
            return coreText("%lld repos", table: "T", 4)
        }
        #expect(inside == "4 repositórios")
        #expect(coreText("%lld repos", table: "T", 4) == "4 repos")
    }

    @Test("CF-217 concurrent hooks stay apart") func concurrentHooks() async {
        let a: CoreTextHook = { key, _ in "A " + key }
        let b: CoreTextHook = { key, _ in "B " + key }
        let wrong = await withTaskGroup(of: Bool.self) { group in
            for i in 0..<100 {
                group.addTask {
                    if i.isMultiple(of: 2) {
                        return await withCoreText(a) { () async -> Bool in
                            await Task.yield()
                            return coreText("%lld repos", table: "T", i) == "A \(i) repos"
                        }
                    }
                    return await withCoreText(b) { () async -> Bool in
                        await Task.yield()
                        return coreText("%lld repos", table: "T", i) == "B \(i) repos"
                    }
                }
            }
            var wrong = 0
            for await ok in group where !ok { wrong += 1 }
            return wrong
        }
        #expect(wrong == 0)
        #expect(coreText("%lld repos", table: "T", 3) == "3 repos")
    }

    @Test("CF-217 output language from locale") func outputLanguage() {
        for id in ["pt-BR", "pt_BR", "pt"] { #expect(OutputLanguage(localeIdentifier: id) == .ptBR) }
        for id in ["en", "fr", "", "PT", "pt-br", "pt_br", "pt-PT"] { #expect(OutputLanguage(localeIdentifier: id) == .en) }
        #expect(OutputLanguage.ptBR.promptName == "Brazilian Portuguese")
        #expect(OutputLanguage.en.promptName == "English")
        #expect(OutputLanguage.ptBR.rawValue == "pt-BR")
    }
}
