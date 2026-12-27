import Foundation
import Synchronization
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

    @Test("CF-271 nested withCoreText and inEnglish scopes keep constant stack depth") func nestedScopesAndRebinding() {
        // Nest at least 3 deep across withCoreText and inEnglish, exercising DecisionOption.openCard, keyed, and coreText.
        let outer: CoreTextHook = { key, _ in "OUTER:" + key }
        let inner: CoreTextHook = { key, _ in "INNER:" + key }
        withCoreText(outer) {
            let outerOpen = DecisionOption.openCard
            #expect(outerOpen.label == "OUTER:Open the card")
            #expect(outerOpen.detail == "OUTER:Read everything on the card.")
            #expect(outerOpen.key == "Open the card")

            inEnglish {
                let englishOpen = DecisionOption.openCard
                #expect(englishOpen.label == "Open the card")
                #expect(englishOpen.detail == "Read everything on the card.")
                #expect(englishOpen.key == "Open the card")

                withCoreText(inner) {
                    let innerOpen = DecisionOption.openCard
                    #expect(innerOpen.label == "INNER:Open the card")
                    #expect(innerOpen.key == "Open the card")

                    let custom = keyed {
                        DecisionOption(
                            label: coreText("Look at the pull request", table: "Decisions"),
                            detail: coreText("Opens it on GitHub.", table: "Decisions"),
                            action: .openCard
                        )
                    }
                    #expect(custom.label == "INNER:Look at the pull request")
                    #expect(custom.key == "Look at the pull request")

                    inEnglish {
                        #expect(coreText("Open the card", table: "Decisions") == "Open the card")
                    }
                    #expect(coreText("Open the card", table: "Decisions") == "INNER:Open the card")
                }
                #expect(coreText("Open the card", table: "Decisions") == "Open the card")
            }
            #expect(coreText("Open the card", table: "Decisions") == "OUTER:Open the card")
        }

        // Propagating CoreText.override across scopes (as detachedKeepingText does) must not wrap the
        // closure in a new pair of reabstraction thunks on every hop.
        let lastDepth = Mutex(0)
        let probe: CoreTextHook = { key, _ in
            lastDepth.withLock { $0 = Thread.callStackReturnAddresses.count }
            return "P:" + key
        }
        func measureExtraFrames() -> Int {
            let caller = Thread.callStackReturnAddresses.count
            _ = DecisionOption.openCard
            return lastDepth.withLock { $0 } - caller
        }
        func rebind(_ hops: Int) -> Int {
            guard hops > 0 else { return measureExtraFrames() }
            let saved = CoreText.override
            return CoreText.$override.withValue(saved) { rebind(hops - 1) }
        }
        let (baseline, afterHops) = withCoreText(probe) {
            (rebind(0), rebind(20))
        }
        #expect(afterHops == baseline)
    }

    @Test("CF-271 Mutex-backed installed hook slot keeps constant stack depth across repeated reads") func installedSlotNoStackGrowth() {
        let slot = CoreText.Slot()
        let lastDepth = Mutex(0)
        slot.install { key, table in
            lastDepth.withLock { $0 = Thread.callStackReturnAddresses.count }
            return "\(table):\(key)"
        }
        // Second install is ignored, matching CoreText.install semantics.
        slot.install { key, _ in "IGNORED:" + key }

        func callOnce() -> (String, Int) {
            let caller = Thread.callStackReturnAddresses.count
            let value = slot.current?("Open the card", "Decisions") ?? ""
            return (value, lastDepth.withLock { $0 } - caller)
        }

        let (firstValue, firstExtra) = callOnce()
        #expect(firstValue == "Decisions:Open the card")
        var lastValue = firstValue
        var lastExtra = firstExtra
        for _ in 0..<2_000 {
            (lastValue, lastExtra) = callOnce()
        }
        #expect(lastValue == "Decisions:Open the card")
        #expect(lastExtra == firstExtra)
    }
}
