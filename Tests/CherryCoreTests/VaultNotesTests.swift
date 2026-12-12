import Foundation
import Testing
@testable import CherryCore

// Step 8, Part A (R130–R136): the notes Cherry Flow owns in a project vault. Every name here is invented.

private let day = noon

private func facts(reviews: [VaultReviewLine] = [], decisions: [String] = [], phase: String = "building", discarded: Bool = false) -> VaultCardFacts {
    VaultCardFacts(id: "CF-301", project: "Storefront", title: "Save the cart", feature: "Saved cart", repo: "acme/storefront",
                   pr: "https://github.com/acme/storefront/pull/12", phase: phase, created: ago(600), started: ago(300), done: nil,
                   reviews: reviews, decisions: decisions, discarded: discarded)
}

@Suite struct VaultNotesTests {
    @Test("R131 a card note is the same bytes for the same facts, and marks itself as generated") func deterministic() {
        let a = cardNote(existing: nil, facts: facts(), on: day), b = cardNote(existing: nil, facts: facts(), on: day)
        #expect(a == b)
        #expect(a.hasPrefix("---\nid: CF-301\nproject: Storefront\ngenerated: true\ngenerator: cherry-flow\n"))
        #expect(a.contains("updated: 2026-12-08\n"))
        #expect(a.contains("Cherry Flow rewrites this note"))
        #expect(a.contains("[[Features/Saved cart]]"))
        #expect(a.contains("<!-- cherry-flow:begin digest -->") && a.contains("<!-- cherry-flow:end digest -->"))
    }

    @Test("R132 review log: one line per round with head, verdict and finding ids") func reviewLog() {
        let r = [VaultReviewLine(round: 1, head: "c10ed88aa", verdict: "FAIL", open: ["F1", "F2"], fixed: [], new: ["F1", "F2"]),
                 VaultReviewLine(round: 2, head: "d20ee99bb", verdict: "PASS", open: [], fixed: ["F1", "F2"], new: [])]
        let note = cardNote(existing: nil, facts: facts(reviews: r), on: day)
        #expect(note.contains("- Round 1 · c10ed88 · FAIL · open F1, F2 · new F1, F2\n"))
        #expect(note.contains("- Round 2 · d20ee99 · PASS · fixed F1, F2\n"))
    }

    @Test("R132 a rewritten card note keeps the digest that is there") func keepsDigest() {
        var first = cardNote(existing: nil, facts: facts(), on: day)
        first = replaceBlock(in: first, name: "digest", with: "The cart is saved per account.").text
        let again = cardNote(existing: first, facts: facts(phase: "done"), on: day)
        #expect(again.contains("The cart is saved per account."))
        #expect(again.contains("Phase: done"))
    }

    @Test("R143 a discarded card's note says so in its frontmatter") func discarded() {
        #expect(cardNote(existing: nil, facts: facts(discarded: true), on: day).contains("status: discarded\n"))
    }

    @Test("R133 a feature note lists stages with pins and its cards in plan order") func featureNoteStages() {
        let f = VaultFeatureFacts(id: "dl-1", project: "Storefront", name: "Saved cart", promise: "People find their cart again.",
                                  scenarios: ["S1 I log in on my phone, I see my cart"], outOfScope: ["Guest carts"], estimate: "6–9 h",
                                  stages: [VaultStageLine(kind: "local", status: "approved", pins: ["acme/storefront@abc1234"], link: "http://localhost:3000", at: ago(30), reason: nil),
                                           VaultStageLine(kind: "dev", status: "skipped", pins: [], link: nil, at: nil, reason: "No dev environment for this")],
                                  cards: ["CF-301", "CF-302"])
        let note = featureNote(facts: f, on: day)
        #expect(note.contains("## Stages"))
        #expect(note.contains("- local · approved · acme/storefront@abc1234 · http://localhost:3000"))
        #expect(note.contains("- dev · skipped · No dev environment for this"))
        let a = note.range(of: "[[Cards/CF-301]]")!, b = note.range(of: "[[Cards/CF-302]]")!
        #expect(a.lowerBound < b.lowerBound)
    }

    @Test("R135/R130 the index block is replaced, and every line outside it is kept") func indexKeepsOwnLines() {
        let mine = "# Storefront\n\nMy own words.\n\n<!-- cherry-flow:begin index -->\nold\n<!-- cherry-flow:end index -->\n\nMore of mine.\n"
        let r = replaceBlock(in: mine, name: "index", with: indexBlock(features: [VaultIndexFeature(name: "Saved cart", status: "In progress")], doneCards: ["CF-300"]))
        #expect(!r.appended)
        #expect(r.text.hasPrefix("# Storefront\n\nMy own words.\n\n<!-- cherry-flow:begin index -->\n"))
        #expect(r.text.hasSuffix("<!-- cherry-flow:end index -->\n\nMore of mine.\n"))
        #expect(r.text.contains("[[Features/Saved cart]] · In progress") && r.text.contains("[[Cards/CF-300]]") && !r.text.contains("\nold\n"))
    }

    @Test("R136 broken markers are not guessed at: a fresh block goes at the end") func brokenMarkers() {
        let broken = "# Notes\n<!-- cherry-flow:begin index -->\nhalf a block, no end\n"
        let r = replaceBlock(in: broken, name: "index", with: "new")
        #expect(r.appended)
        #expect(r.text.hasPrefix(broken))
        #expect(r.text.hasSuffix("\n<!-- cherry-flow:begin index -->\nnew\n<!-- cherry-flow:end index -->\n"))
    }

    @Test("R134 the decisions log only appends, and an event id is never appended twice") func decisionsLog() throws {
        let line = decisionLine(at: Date(timeIntervalSince1970: 1_796_731_260), card: "CF-301", what: "answered: Fix only these", text: String(repeating: "x", count: 200), id: "CF-301/answer/1", zone: TimeZone(identifier: "UTC")!)
        #expect(line.hasPrefix("- 2026-12-08 12:01 · CF-301 · answered: Fix only these — "))
        #expect(line.hasSuffix(" %%CF-301/answer/1%%"))
        #expect(line.components(separatedBy: " — ")[1].filter { $0 == "x" }.count == 140)
        let once = try #require(appendLogLine(to: "# Decisions log\n", line: line, id: "CF-301/answer/1"))
        #expect(once == "# Decisions log\n" + line + "\n")
        #expect(appendLogLine(to: once, line: line, id: "CF-301/answer/1") == nil)
        #expect(appendLogLine(to: "no newline at end", line: "- a %%x%%", id: "x") == "no newline at end\n- a %%x%%\n")
    }

    // CF-228: notes follow the feature's language; notes already there keep theirs.

    private static func feature(_ language: OutputLanguage? = nil) -> VaultFeatureFacts {
        VaultFeatureFacts(id: "dl-1", project: "Storefront", name: "Saved cart", promise: "People find their cart again.",
                          scenarios: ["S1 I log in on my phone, I see my cart"], outOfScope: ["Guest carts"], estimate: "6–9 h",
                          stages: [VaultStageLine(kind: "local", status: "approved", pins: ["acme/storefront@abc1234"], link: "http://localhost:3000", at: nil, reason: nil)],
                          cards: ["CF-301"], language: language)
    }
    private static func card(_ language: OutputLanguage? = nil) -> VaultCardFacts {
        VaultCardFacts(id: "CF-301", project: "Storefront", title: "Save the cart", feature: "Saved cart", repo: "acme/storefront", pr: nil,
                       phase: "building", created: nil, started: nil, done: nil, reviews: [], decisions: [], discarded: false, language: language)
    }
    private static let rewrite = "_Cherry Flow rewrites this note from its own data. Write in the digest block or in your own notes; anything else here is replaced._\n"
    private static let englishFeature = "---\nid: dl-1\nproject: Storefront\ngenerated: true\ngenerator: cherry-flow\nupdated: 2026-12-08\n---\n\n# Saved cart\n\n" + rewrite
        + "\nPeople find their cart again.\n\nEstimate: 6–9 h\n\n## Scenarios\n\n- S1 I log in on my phone, I see my cart\n\n## Out of scope\n\n- Guest carts\n\n"
        + "## Stages\n\n- local · approved · acme/storefront@abc1234 · http://localhost:3000\n\n## Cards\n\n- [[Cards/CF-301]]\n"
    private static let englishCard = "---\nid: CF-301\nproject: Storefront\ngenerated: true\ngenerator: cherry-flow\nupdated: 2026-12-08\n---\n\n# CF-301 Save the cart\n\n" + rewrite
        + "\nFeature: [[Features/Saved cart]]\nRepo: acme/storefront\nPhase: building\n\n## Review log\n\nNone yet.\n\n## Decisions\n\nNone yet.\n\n## Digest\n\n"
        + "<!-- cherry-flow:begin digest -->\n<!-- cherry-flow:end digest -->\n"

    @Test("CF-228 a new pt-BR feature note says lang: pt-BR and has Portuguese headings") func ptBRFeatureNote() {
        let note = featureNote(existing: nil, facts: Self.feature(.ptBR), on: day)
        #expect(note.contains("\nlang: pt-BR\n"))
        for h in ["## Cenários", "## Fora do escopo", "## Etapas", "## Cards", "Estimativa: 6–9 h"] { #expect(note.contains(h)) }
        #expect(!note.contains("## Scenarios") && !note.contains("Cherry Flow rewrites"))
        #expect(note.contains("[[Cards/CF-301]]") && note.contains("- local · approved · acme/storefront@abc1234"))
    }

    @Test("CF-228 a new English note is byte-identical to the English output before languages") func englishUnchanged() {
        #expect(featureNote(existing: nil, facts: Self.feature(), on: day) == Self.englishFeature)
        #expect(featureNote(existing: nil, facts: Self.feature(.en), on: day) == Self.englishFeature)
        #expect(cardNote(existing: nil, facts: Self.card(), on: day) == Self.englishCard)
        #expect(cardNote(existing: nil, facts: Self.card(.en), on: day) == Self.englishCard)
    }

    @Test("CF-228 a new pt-BR card note has Portuguese headings and labels") func ptBRCardNote() {
        let note = cardNote(existing: nil, facts: Self.card(.ptBR), on: day)
        #expect(note.contains("\nlang: pt-BR\n"))
        for h in ["## Registro de revisão", "## Decisões", "## Resumo", "Nada ainda.", "Funcionalidade: [[Features/Saved cart]]", "Fase: building"] { #expect(note.contains(h)) }
        #expect(!note.contains("## Review log") && !note.contains("None yet."))
    }

    @Test("CF-228 rewriting an English note without lang, with pt-BR facts, keeps it English and keeps its digest") func oldNotesStayEnglish() {
        let old = replaceBlock(in: Self.englishCard, name: "digest", with: "The cart is saved per account.").text
        let again = cardNote(existing: old, facts: Self.card(.ptBR), on: day)
        #expect(again == old)
        #expect(!again.contains("lang:"))
        let feature = featureNote(existing: Self.englishFeature, facts: Self.feature(.ptBR), on: day)
        #expect(feature == Self.englishFeature)
    }

    @Test("CF-228 a rewrite keeps the lang already in the note") func keepsLang() {
        let pt = cardNote(existing: nil, facts: Self.card(.ptBR), on: day)
        let again = cardNote(existing: pt, facts: Self.card(nil), on: day)
        #expect(again == pt)
        let ptFeature = featureNote(existing: nil, facts: Self.feature(.ptBR), on: day)
        #expect(featureNote(existing: ptFeature, facts: Self.feature(.en), on: day) == ptFeature)
    }

    @Test("CF-228 blockContent finds the digest block in a pt-BR note") func ptBRDigestBlock() {
        let note = replaceBlock(in: cardNote(existing: nil, facts: Self.card(.ptBR), on: day), name: "digest", with: "O carrinho fica salvo.")
        #expect(!note.appended)
        #expect(blockContent(in: note.text, name: "digest") == "O carrinho fica salvo.")
        #expect(cardNote(existing: note.text, facts: Self.card(.ptBR), on: day).contains("O carrinho fica salvo."))
    }

    @Test("CF-228 file names and the updated date do not depend on the language") func sameNameAndDate() {
        func updated(_ s: String) -> String? { s.split(separator: "\n").first { $0.hasPrefix("updated: ") }.map(String.init) }
        #expect(featureNotePath(Self.feature(.ptBR).name) == featureNotePath(Self.feature().name))
        #expect(cardNotePath(Self.card(.ptBR).id) == cardNotePath(Self.card().id))
        #expect(updated(featureNote(existing: nil, facts: Self.feature(.ptBR), on: day)) == "updated: 2026-12-08")
        #expect(updated(cardNote(existing: nil, facts: Self.card(.ptBR), on: day)) == updated(cardNote(existing: nil, facts: Self.card(), on: day)))
    }

    @Test("CF-228 a card's note takes its feature's language: deliverable, else feature note, else English") func cardLanguage() {
        var d = Deliverable(project: "Storefront", feature: "Saved cart", name: "Saved cart"); d.language = .ptBR
        #expect(featureLanguage(name: "Saved cart", deliverables: [d], existingFeatureNote: nil) == .ptBR)
        let e = featureCreatedEvent(d, cards: [("CF-301", "Save the cart", "acme/storefront")], index: [], at: noon)
        let cards = e.changes.compactMap { if case .card(let f) = $0 { return f }; return nil }
        #expect(cards.count == 1 && cards.allSatisfy { $0.language == .ptBR })
        #expect(cardNote(existing: nil, facts: cards[0], on: day).contains("\nlang: pt-BR\n"))
        #expect(e.changes.contains { if case .feature(let f) = $0 { return f.language == .ptBR }; return false })

        let ptNote = featureNote(existing: nil, facts: Self.feature(.ptBR), on: day)
        #expect(featureLanguage(name: "Saved cart", deliverables: [], existingFeatureNote: ptNote) == .ptBR)
        #expect(featureLanguage(name: "Saved cart", deliverables: [], existingFeatureNote: Self.englishFeature) == .en)
        #expect(featureLanguage(name: "Saved cart", deliverables: [], existingFeatureNote: nil) == .en)
        #expect(featureLanguage(name: nil, deliverables: [d], existingFeatureNote: ptNote) == .en)
        var other = d; other.feature = "Wish list"
        #expect(featureLanguage(name: "Saved cart", deliverables: [other], existingFeatureNote: nil) == .en)
    }

    @Test("CF-228 the digest prompt asks for Brazilian Portuguese for a pt-BR feature; English is unchanged") func digestLanguage() {
        let en = digestPrompt(facts: Self.card(), cardText: "Topic: Saved cart")
        #expect(digestPrompt(facts: Self.card(), cardText: "Topic: Saved cart", language: .en) == en)
        #expect(en.hasPrefix("Write the digest of a finished task for Sergio's project notes, in at most 120 words of plain English: what changed,"))
        let pt = digestPrompt(facts: Self.card(), cardText: "Topic: Saved cart", language: .ptBR)
        #expect(pt.contains("Brazilian Portuguese") && !pt.contains("plain English"))
    }

    @Test("CF-228 the vault writer keeps an English feature note English") func writerKeepsLanguage() throws {
        let vault = FileManager.default.temporaryDirectory.appendingPathComponent("cf228-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: vault) }
        let fs = LocalVaultFiles()
        try fs.createFolder(vault.appendingPathComponent("Features", isDirectory: true))
        let url = vault.appendingPathComponent(featureNotePath("Saved cart"))
        try Data(Self.englishFeature.utf8).write(to: url)
        let e = VaultEvent(id: "x", project: "Storefront", message: "x", changes: [.feature(Self.feature(.ptBR))], at: noon)
        _ = try applyVaultEvent(e, vault: vault, fs: fs, on: day)
        #expect(try fs.read(url)?.text == Self.englishFeature)
    }
}
