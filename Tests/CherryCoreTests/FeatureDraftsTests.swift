import Foundation
import Testing
@testable import CherryCore

private let day: TimeInterval = 24 * 3600

private func question(_ id: String, _ field: DeliverableField?, multi: Bool = false) -> FeatureQuestion {
    FeatureQuestion(id: id, text: "What about \(id)?", why: "It shapes the deliverable", field: field,
                    recommended: .init(label: "Recommended \(id)"), alternatives: [.init(label: "Other \(id)")], multiSelect: multi)
}

/// A draft with the interviewer's first question on screen.
private func asking(_ q: FeatureQuestion, at: Date = noon) -> FeatureDraft {
    var d = FeatureDraft(id: "f1", project: "Storefront", description: "Upload photos in the background", at: ago(60))
    _ = d.apply(.question(q), revision: d.revision, now: at)
    return d
}

/// A lock proposal shaped like part F's: name, promise, 2 scenarios and where it runs always filled; the guessed lines marked.
private func fullProposal(feature: String = "Background upload", defaulted: Set<DeliverableField> = [.runsIn]) -> DeliverableDraft {
    DeliverableDraft(feature: feature, name: "Upload", promise: "Their promise",
                     scenarios: [AcceptanceScenario(id: "S1", text: "I open X, do Y, I see Z"), AcceptanceScenario(id: "S2", text: "I open A, do B, I see C")],
                     runsIn: .production, defaulted: defaulted)
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

@Suite struct FeatureDraftsTests {
    @Test("R73.a save, remove, active newest touched first, archived") func book() {
        var drafts = FeatureDrafts()
        let old = FeatureDraft(id: "a", project: "Storefront", description: "Old", at: ago(300))
        let new = FeatureDraft(id: "b", project: "Storefront", description: "New", at: ago(10))
        var gone = FeatureDraft(id: "c", project: "Billing", description: "Shelved", at: ago(200)); gone.archivedAt = ago(5)
        drafts.save(old); drafts.save(new); drafts.save(gone)
        #expect(drafts.active.map(\.id) == ["b", "a"])
        #expect(drafts.archived.map(\.id) == ["c"])
        var changed = old; changed.description = "Old, edited"; changed.touchedAt = noon
        drafts.save(changed)
        #expect(drafts.active.map(\.id) == ["a", "b"] && drafts.active.first?.description == "Old, edited")
        drafts.remove("a")
        #expect(drafts.active.map(\.id) == ["b"] && drafts.draft("a") == nil && drafts.draft("b") == new)
    }

    @Test("R73.a drafts go to feature-drafts-<board>.json and come back the same") func roundTrip() throws {
        let folder = try temporaryFolder()
        let file = featureDraftsFile(folder: folder, board: "Cherry/Flow board!")
        #expect(file.lastPathComponent == "feature-drafts-CherryFlowboard.json")
        var draft = asking(question("q1", .promise))
        draft.threads[.interviewer] = "thread-1"
        draft.threadProviders[.interviewer] = "codex"
        _ = draft.answer(FeatureAnswer(question: "q1", chosen: ["Recommended q1"], tookRecommendation: true, at: noon), now: noon)
        var drafts = FeatureDrafts(); drafts.save(draft)
        try saveFeatureDrafts(drafts, to: file)
        let back = try loadFeatureDrafts(from: file, now: noon)
        #expect(back.drafts == drafts && back.keptAside == nil)
        let none = try loadFeatureDrafts(from: folder.appendingPathComponent("feature-drafts-missing.json"), now: noon)
        #expect(none.drafts == FeatureDrafts() && none.keptAside == nil)
    }

    @Test func loadsThePreviousInterviewerProviderKey() throws {
        var draft = asking(question("q1", .promise))
        draft.threads[.interviewer] = "thread-1"
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        object.removeValue(forKey: "threadProviders")
        object["interviewerProvider"] = "codex"
        let saved = try JSONSerialization.data(withJSONObject: object)
        draft.threadProviders[.interviewer] = "codex"
        #expect(try JSONDecoder().decode(FeatureDraft.self, from: saved) == draft)
    }

    @Test("R73.a a file that can't be read is kept aside, never overwritten") func unreadable() throws {
        let folder = try temporaryFolder()
        let file = featureDraftsFile(folder: folder, board: "B1")
        let broken = Data("{ not json, but what he wrote".utf8)
        try broken.write(to: file)
        let loaded = try loadFeatureDrafts(from: file, now: noon)
        #expect(loaded.drafts == FeatureDrafts())
        let aside = try #require(loaded.keptAside)
        #expect(aside.lastPathComponent == "feature-drafts-B1.unreadable-\(Int(noon.timeIntervalSince1970)).json")
        let kept = try Data(contentsOf: aside)
        #expect(kept == broken)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // Saving afterwards writes a fresh file and leaves the kept one alone.
        var drafts = FeatureDrafts(); drafts.save(FeatureDraft(id: "n", project: "Storefront", description: "New", at: noon))
        try saveFeatureDrafts(drafts, to: file)
        let keptStill = try Data(contentsOf: aside), reloaded = try loadFeatureDrafts(from: file, now: noon).drafts
        #expect(keptStill == broken && reloaded == drafts)
        // A second unreadable file the same second does not replace the first one kept.
        try broken.write(to: file)
        let again = try #require(try loadFeatureDrafts(from: file, now: noon).keptAside)
        let first = try Data(contentsOf: aside), second = try Data(contentsOf: again)
        #expect(again != aside && first == broken && second == broken)
    }

    @Test("R73.b drafts untouched 14 days are archived, never deleted, and can be restored") func archive() {
        var drafts = FeatureDrafts()
        drafts.save(FeatureDraft(id: "stale", project: "Storefront", description: "Old", at: noon.addingTimeInterval(-14 * day)))
        drafts.save(FeatureDraft(id: "fresh", project: "Storefront", description: "Recent", at: noon.addingTimeInterval(-13 * day)))
        var shelved = FeatureDraft(id: "shelved", project: "Storefront", description: "Already", at: noon.addingTimeInterval(-40 * day)); shelved.archivedAt = ago(1)
        drafts.save(shelved)
        let archived = drafts.archiveStale(now: noon)
        #expect(archived == ["stale"])
        #expect(drafts.draft("stale")?.archivedAt == noon)
        #expect(drafts.draft("shelved")?.archivedAt == ago(1))
        #expect(drafts.active.map(\.id) == ["fresh"] && Set(drafts.archived.map(\.id)) == ["stale", "shelved"])
        let later = drafts.archiveStale(now: noon.addingTimeInterval(400 * day))
        #expect(later == ["fresh"])
        #expect(Set(drafts.archived.map(\.id)) == ["stale", "shelved", "fresh"]) // nothing deleted
        let restored = drafts.restore(id: "stale", now: noon)
        #expect(restored)
        #expect(drafts.draft("stale")?.archivedAt == nil && drafts.draft("stale")?.touchedAt == noon)
        #expect(drafts.active.map(\.id) == ["stale"])
        let next = drafts.archiveStale(now: noon.addingTimeInterval(day)), nobody = drafts.restore(id: "nobody", now: noon)
        #expect(next.isEmpty) // restoring touched it
        #expect(!nobody)
    }

    @Test("R73.c a reply written against an older revision changes nothing") func staleReply() {
        var d = asking(question("q1", .promise))
        let sent = d.revision
        _ = d.answer(FeatureAnswer(question: "q1", chosen: ["Recommended q1"], tookRecommendation: true, at: noon), now: noon)
        let before = d
        let stale = d.apply(.question(question("q2", .steps)), revision: sent, now: noon.addingTimeInterval(60))
        #expect(!stale)
        #expect(d == before)
        let current = d.apply(.question(question("q2", .steps)), revision: d.revision, now: noon.addingTimeInterval(60))
        #expect(current)
        #expect(d.open?.id == "q2" && d.revision == before.revision + 1 && d.touchedAt == noon.addingTimeInterval(60))
    }

    @Test("R73.c replies move the draft: started, question, proposeLock, research, plan, verdict") func replies() {
        var d = FeatureDraft(id: "f", project: "Storefront", description: "Upload", at: ago(60))
        let started = d.apply(.started(feature: "Background upload", size: .medium), revision: 0, now: ago(50))
        #expect(started)
        #expect(d.deliverable.feature == "Background upload" && d.size == .medium && d.revision == 1 && d.touchedAt == ago(50))
        _ = d.apply(.question(question("q1", .promise)), revision: 1, now: ago(40))
        #expect(d.open?.id == "q1" && d.asked.map(\.id) == ["q1"])
        var proposal = fullProposal(feature: "Background upload"); proposal.promise = "Photos upload while I browse"
        _ = d.apply(.proposeLock(proposal), revision: d.revision, now: ago(30))
        #expect(d.deliverable.promise == "Photos upload while I browse" && d.open == nil && !d.locked)
        d.lock(now: ago(25))
        _ = d.apply(.research([ResearchNote(text: "Use background sessions", source: "Apple, 2026")]), revision: d.revision, now: ago(20))
        #expect(d.plan?.research.count == 1 && d.phase == .cards)
        let plan = FeaturePlan(cards: [CardDraft(ref: "D1", title: "[Storefront] Upload", repo: "acme/storefront", desc: "")])
        _ = d.apply(.plan(plan), revision: d.revision, now: ago(15))
        #expect(d.plan?.cards.map(\.ref) == ["D1"] && d.plan?.research.count == 1 && d.phase == .check)
        _ = d.apply(.verdict(RefuterVerdict(passed: true, findings: [])), revision: d.revision, now: ago(10))
        #expect(d.phase == .review)
    }

    @Test("R73.c an answer fills the line its question names and is logged") func answer() {
        var d = asking(question("q1", .promise))
        let r = d.revision
        _ = d.answer(FeatureAnswer(question: "q1", chosen: [], typed: "  Photos upload while I browse ", tookRecommendation: false, at: noon), now: noon)
        #expect(d.deliverable.promise == "Photos upload while I browse" && d.open == nil && d.answers.count == 1 && d.revision == r + 1 && d.touchedAt == noon)

        _ = d.apply(.question(question("q2", .runsIn)), revision: d.revision, now: noon)
        _ = d.answer(FeatureAnswer(question: "q2", chosen: ["Production"], tookRecommendation: true, at: noon), now: noon)
        #expect(d.deliverable.runsIn == .production)
        _ = d.apply(.question(question("q3", .runsIn)), revision: d.revision, now: noon)
        _ = d.answer(FeatureAnswer(question: "q3", chosen: [], typed: "staging", tookRecommendation: false, at: noon), now: noon)
        #expect(d.deliverable.runsIn == .test("staging"))

        _ = d.apply(.question(question("q4", .scenarios, multi: true)), revision: d.revision, now: noon)
        _ = d.answer(FeatureAnswer(question: "q4", chosen: ["I open X, do Y, I see Z", "I open A, do B, I see C"], tookRecommendation: true, at: noon), now: noon)
        #expect(d.deliverable.scenarios == [AcceptanceScenario(id: "S1", text: "I open X, do Y, I see Z"), AcceptanceScenario(id: "S2", text: "I open A, do B, I see C")])

        _ = d.apply(.question(question("q5", .outOfScope, multi: true)), revision: d.revision, now: noon)
        _ = d.answer(FeatureAnswer(question: "q5", chosen: ["Video"], typed: "Android\nOffline", tookRecommendation: false, at: noon), now: noon)
        #expect(d.deliverable.outOfScope == ["Video", "Android", "Offline"] && d.answers.count == 5)
    }

    @Test("R73.c reopen clears the line, closes the question and marks it for the interviewer") func reopen() {
        var d = asking(question("q1", .promise))
        _ = d.answer(FeatureAnswer(question: "q1", chosen: ["Recommended q1"], tookRecommendation: true, at: noon), now: noon)
        _ = d.apply(.question(question("q2", .steps)), revision: d.revision, now: noon)
        #expect(d.deliverable.promise == "Recommended q1" && d.reopened.isEmpty)
        let r = d.revision
        let reopened = d.reopen(field: .promise, now: noon.addingTimeInterval(5))
        #expect(reopened == .promise)
        #expect(d.deliverable.promise.isEmpty && d.open == nil && d.revision == r + 1 && d.touchedAt == noon.addingTimeInterval(5))
        #expect(d.reopened == [.promise])
        // A question written before the reopen is now stale.
        let stale = d.apply(.question(question("q3", .link)), revision: r, now: noon)
        #expect(!stale)
        _ = d.apply(.question(question("q4", .promise)), revision: d.revision, now: noon)
        _ = d.answer(FeatureAnswer(question: "q4", chosen: [], typed: "Uploads keep going", tookRecommendation: false, at: noon), now: noon)
        #expect(d.deliverable.promise == "Uploads keep going" && d.reopened.isEmpty)
        // Nothing to reopen on a line that was never filled.
        let never = d.reopen(field: .link, now: noon)
        #expect(never == nil)
    }

    @Test("R73.c lock seals the deliverable and starts research") func lock() {
        var d = asking(question("q1", .promise))
        let r = d.revision
        d.lock(now: noon)
        #expect(d.locked && d.open == nil && d.phase == .research && d.revision == r + 1 && d.touchedAt == noon)
    }

    @Test("R73.c that's enough marks unanswered lines as defaults") func enough() {
        var d = asking(question("q1", .promise))
        _ = d.answer(FeatureAnswer(question: "q1", chosen: ["Recommended q1"], tookRecommendation: true, at: noon), now: noon)
        _ = d.apply(.question(question("q2", .steps)), revision: d.revision, now: noon)
        let r = d.revision
        d.enough(now: noon.addingTimeInterval(9))
        #expect(d.deliverable.defaulted == [.name, .scenarios, .runsIn, .outOfScope, .steps, .link])
        #expect(d.deliverable.runsIn == .production) // the default place
        #expect(d.open == nil && d.revision == r + 1 && d.touchedAt == noon.addingTimeInterval(9))
        // Answering a defaulted line later makes it his own.
        _ = d.apply(.question(question("q3", .link)), revision: d.revision, now: noon)
        _ = d.answer(FeatureAnswer(question: "q3", chosen: [], typed: "https://example.com", tookRecommendation: false, at: noon), now: noon)
        #expect(!d.deliverable.defaulted.contains(.link) && d.deliverable.link == "https://example.com")
    }

    @Test("R73.c rename refuses a name already used in the project, case-insensitively") func rename() {
        var d = FeatureDraft(id: "f", project: "Storefront", description: "Upload", at: ago(60))
        _ = d.apply(.started(feature: "Background upload", size: .small), revision: 0, now: ago(50))
        let r = d.revision
        let taken = d.rename(feature: " background UPLOAD ", existing: ["Background Upload", "Checkout"], now: noon)
        let topic = d.rename(feature: "checkout", existing: ["Background Upload", "Checkout"], now: noon)
        let blank = d.rename(feature: "   ", existing: [], now: noon)
        #expect(!taken && !topic && !blank)
        #expect(d.deliverable.feature == "Background upload" && d.revision == r)
        let renamed = d.rename(feature: " Photo upload ", existing: ["Background Upload", "Checkout"], now: noon)
        #expect(renamed)
        #expect(d.deliverable.feature == "Photo upload" && d.revision == r + 1 && d.touchedAt == noon)
    }

    @Test("R73.d recommendation rate is the share of answers that took the recommendation") func rate() {
        #expect(recommendationRate([]) == nil)
        #expect(recommendationRate([FeatureDraft(project: "Storefront", description: "", at: noon)]) == nil)
        var a = FeatureDraft(project: "Storefront", description: "", at: noon), b = a
        a.answers = [true, true, false].map { FeatureAnswer(question: "q", chosen: [], tookRecommendation: $0, at: noon) }
        b.answers = [FeatureAnswer(question: "q", chosen: [], tookRecommendation: true, at: noon)]
        #expect(recommendationRate([a, b]) == 0.75)
    }

    @Test("R73.c reopen is stored: marked on reopen, cleared by an answer to that line and by enough") func reopenStored() {
        var d = asking(question("q1", .promise))
        _ = d.answer(FeatureAnswer(question: "q1", chosen: ["Recommended q1"], tookRecommendation: true, at: noon), now: noon)
        _ = d.reopen(field: .promise, now: noon)
        #expect(d.reopened == [.promise])
        var copy = d; copy.answers = [] // the mark does not depend on the log
        #expect(copy.reopened == [.promise])
        d.enough(now: noon)
        #expect(d.reopened.isEmpty)

        // A line filled by the lock proposal can be reopened and is marked.
        var p = FeatureDraft(id: "p", project: "Storefront", description: "Upload", at: ago(60))
        _ = p.apply(.proposeLock(DeliverableDraft(feature: "Upload", steps: "Open the app")), revision: 0, now: noon)
        let fromProposal = p.reopen(field: .steps, now: noon)
        #expect(fromProposal == .steps && p.reopened == [.steps] && p.deliverable.steps.isEmpty)

        // A line left empty and defaulted by enough can be reopened and is marked.
        var e = FeatureDraft(id: "e", project: "Storefront", description: "Upload", at: ago(60))
        e.enough(now: noon)
        let fromDefault = e.reopen(field: .name, now: noon)
        #expect(fromDefault == .name && e.reopened == [.name] && !e.deliverable.defaulted.contains(.name))
    }

    @Test("R73.c an answer with nothing in it, or a second answer to the same question, changes nothing") func answerRefusals() {
        var d = asking(question("q1", .promise))
        let before = d
        let empty = d.answer(FeatureAnswer(question: "q1", chosen: [], typed: "  \n ", tookRecommendation: false, at: noon), now: noon)
        #expect(!empty && d == before)
        let first = d.answer(FeatureAnswer(question: "q1", chosen: ["Recommended q1"], tookRecommendation: true, at: noon), now: noon)
        let afterFirst = d
        let second = d.answer(FeatureAnswer(question: "q1", chosen: ["Other q1"], tookRecommendation: false, at: noon), now: noon)
        #expect(first && !second && d == afterFirst)
        _ = d.reopen(field: .promise, now: noon)
        let again = d.answer(FeatureAnswer(question: "q1", chosen: ["Other q1"], tookRecommendation: false, at: noon), now: noon)
        #expect(again && d.deliverable.promise == "Other q1" && d.reopened.isEmpty && d.answers.count == 2)
    }

    @Test("R73.c where it runs is production only when the answer says exactly that") func runsInMapping() {
        func runs(_ chosen: [String], _ typed: String? = nil, options: [FeatureQuestion.Option] = []) -> RunsIn? {
            var q = question("r", .runsIn)
            if !options.isEmpty { q.recommended = options[0]; q.alternatives = Array(options.dropFirst()) }
            var d = asking(q)
            _ = d.answer(FeatureAnswer(question: "r", chosen: chosen, typed: typed, tookRecommendation: false, at: noon), now: noon)
            return d.deliverable.runsIn
        }
        #expect(runs(["Production"]) == .production)
        #expect(runs([], " PROD ") == .production)
        #expect(runs(["A test environment"], "staging-eu") == .test("staging-eu"))
        #expect(runs(["Production-like staging"]) == .test("Production-like staging"))
        #expect(runs([], "prod mirror") == .test("prod mirror"))
        #expect(runs(["Live"], options: [.init(label: "Live", detail: "production"), .init(label: "Test")]) == .production)
        #expect(runs(["Test"], options: [.init(label: "Live", detail: "production"), .init(label: "Test", detail: "staging")]) == .test("Test"))
    }

    @Test("R73.c a lock proposal fills every line; his answered line is not a default") func proposalKeepsWork() {
        var d = FeatureDraft(id: "f", project: "Storefront", description: "Upload", at: ago(60))
        _ = d.apply(.started(feature: "Background upload", size: .small), revision: 0, now: ago(50))
        _ = d.rename(feature: "Photo upload", existing: [], now: ago(45))
        _ = d.apply(.question(question("q1", .promise)), revision: d.revision, now: ago(40))
        _ = d.answer(FeatureAnswer(question: "q1", chosen: [], typed: "Photos upload while I browse", tookRecommendation: false, at: ago(40)), now: ago(40))
        d.deliverable.link = "https://example.com/mine"
        d.enough(now: ago(30)) // name, scenarios, outOfScope, steps defaulted; runsIn production
        _ = d.apply(.proposeLock(fullProposal(feature: "Something else")), revision: d.revision, now: ago(20))
        #expect(d.deliverable.feature == "Photo upload")
        // The proposal is what Lock saves, so the panel shows it whole: his answer in the interviewer's words.
        #expect(d.deliverable.promise == "Their promise")
        #expect(d.deliverable.name == "Upload" && d.deliverable.scenarios.count == 2 && d.deliverable.runsIn == .production)
        // Lines he never answered stay marked as defaults; the answered one is not.
        #expect(!d.deliverable.defaulted.contains(.promise))
        #expect(d.deliverable.defaulted.isSuperset(of: [.name, .scenarios, .runsIn, .outOfScope, .steps]))
        // With no name yet, the proposal names it.
        var n = FeatureDraft(id: "n", project: "Storefront", description: "Upload", at: ago(60))
        _ = n.apply(.proposeLock(fullProposal(feature: "Fresh name")), revision: 0, now: noon)
        #expect(n.deliverable.feature == "Fresh name")
    }

    @Test("R73.c rename folds case, accents and inner spaces before refusing") func renameFolding() {
        var d = FeatureDraft(id: "f", project: "Storefront", description: "Upload", at: ago(60))
        let spaces = d.rename(feature: "Background  upload", existing: ["Background upload"], now: noon)
        let accents = d.rename(feature: "cafe menu", existing: ["Café Menu"], now: noon)
        let both = d.rename(feature: "CAFÉ\t  MENU", existing: ["cafe menu"], now: noon)
        #expect(!spaces && !accents && !both && d.revision == 0)
        let ok = d.rename(feature: "  Photo   upload ", existing: ["Café Menu"], now: noon)
        #expect(ok && d.deliverable.feature == "Photo upload")
    }

    @Test("R73.c a lock proposal writes answered lines in full and leaves reopened lines alone") func proposalKeepsAnswers() {
        var d = asking(question("q1", .promise))
        _ = d.answer(FeatureAnswer(question: "q1", chosen: [], typed: "MY promise", tookRecommendation: false, at: noon), now: noon)
        _ = d.apply(.question(question("q2", .runsIn)), revision: d.revision, now: noon)
        _ = d.answer(FeatureAnswer(question: "q2", chosen: [], typed: "staging", tookRecommendation: false, at: noon), now: noon)
        _ = d.apply(.question(question("q3", .name)), revision: d.revision, now: noon)
        _ = d.answer(FeatureAnswer(question: "q3", chosen: ["Recommended q3"], tookRecommendation: true, at: noon), now: noon)
        _ = d.reopen(field: .name, now: noon)
        _ = d.apply(.proposeLock(fullProposal(defaulted: [.runsIn, .promise])), revision: d.revision, now: noon)
        #expect(d.deliverable.promise == "Their promise" && d.deliverable.runsIn == .production)
        #expect(d.deliverable.name.isEmpty && d.reopened == [.name])
        #expect(d.deliverable.scenarios.count == 2)
        // He answered promise and runsIn: the proposal's wording of them is not a default, even when it says so.
        #expect(d.deliverable.defaulted.isEmpty)
    }

    @Test("R73.c where it runs reads production loosely and a test place without its prefix") func runsInNormalised() {
        func runs(_ chosen: [String], _ typed: String? = nil) -> RunsIn? {
            var d = asking(question("r", .runsIn))
            _ = d.answer(FeatureAnswer(question: "r", chosen: chosen, typed: typed, tookRecommendation: false, at: noon), now: noon)
            return d.deliverable.runsIn
        }
        for p in ["In production", "production.", "Production (recommended)", "Produção", "live", "producción"] { #expect(runs([p]) == .production, "\(p)") }
        #expect(runs([], "test: staging") == .test("staging"))
        #expect(runs(["Test staging-eu"]) == .test("staging-eu"))
        #expect(runs(["Pre-production"]) == .test("Pre-production"))
        #expect(runs(["Production"], "prod mirror") == .test("prod mirror"))
    }

    @Test("R73.c once locked, answers, reopen, lock proposals and enough change nothing; the plan still moves") func lockedRefuses() {
        var d = asking(question("q1", .promise))
        _ = d.answer(FeatureAnswer(question: "q1", chosen: ["Recommended q1"], tookRecommendation: true, at: noon), now: noon)
        _ = d.apply(.question(question("q2", .steps)), revision: d.revision, now: noon)
        d.lock(now: noon)
        let before = d
        let answered = d.answer(FeatureAnswer(question: "q2", chosen: ["Recommended q2"], tookRecommendation: true, at: noon), now: noon)
        let reopened = d.reopen(field: .promise, now: noon)
        let proposed = d.apply(.proposeLock(fullProposal()), revision: d.revision, now: noon)
        let enough = d.enough(now: noon)
        #expect(!answered && reopened == nil && !proposed && !enough && d == before)
        let research = d.apply(.research([ResearchNote(text: "Note")]), revision: d.revision, now: noon)
        let plan = d.apply(.plan(FeaturePlan()), revision: d.revision, now: noon)
        let verdict = d.apply(.verdict(RefuterVerdict(passed: true, findings: [])), revision: d.revision, now: noon)
        #expect(research && plan && verdict && d.phase == .review)
    }

    @Test("R73.c a chosen label of only spaces and new lines is no answer") func blankLabel() {
        var d = asking(question("q1", .promise))
        let before = d
        let blank = d.answer(FeatureAnswer(question: "q1", chosen: [" \n\t", "\n"], typed: nil, tookRecommendation: true, at: noon), now: noon)
        #expect(!blank && d == before)
    }

    @Test("R73.a a draft saved before reopened existed still loads") func oldDraftLoads() throws {
        var draft = asking(question("q1", .promise))
        draft.threads[.interviewer] = "thread-1"
        _ = draft.answer(FeatureAnswer(question: "q1", chosen: ["Recommended q1"], tookRecommendation: true, at: noon), now: noon)
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        #expect(object["reopened"] != nil)
        object["reopened"] = nil
        let old = try JSONSerialization.data(withJSONObject: object)
        let back = try JSONDecoder().decode(FeatureDraft.self, from: old)
        #expect(back == draft && back.reopened.isEmpty)
        var book = FeatureDrafts(); book.save(draft)
        var bookObject = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(book)) as? [String: Any])
        var all = try #require(bookObject["drafts"] as? [String: Any]), one = try #require(all[draft.id] as? [String: Any])
        one["reopened"] = nil; all[draft.id] = one; bookObject["drafts"] = all
        let folder = try temporaryFolder(), file = folder.appendingPathComponent("feature-drafts-old.json")
        try JSONSerialization.data(withJSONObject: bookObject).write(to: file)
        let loaded = try loadFeatureDrafts(from: file, now: noon)
        #expect(loaded.keptAside == nil && loaded.drafts == book)
    }

    // MARK: Final review: "one more thing" and the proposal's own defaults

    @Test("Fix 3 a line the proposal fills is a default only when the proposal lists it in defaulted") func proposalDefaultsFromItsList() {
        var d = FeatureDraft(id: "f", project: "Storefront", description: "Upload", at: ago(60))
        _ = d.apply(.proposeLock(fullProposal(defaulted: [.runsIn])), revision: 0, now: noon)
        #expect(d.deliverable.name == "Upload" && d.deliverable.scenarios.count == 2)
        #expect(d.deliverable.defaulted == [.runsIn])
    }

    @Test("Fix 3 after that's enough, every line a proposal fills stays a default") func proposalAfterEnough() {
        var d = FeatureDraft(id: "f", project: "Storefront", description: "Upload", at: ago(60))
        d.enough(now: ago(30))
        _ = d.apply(.proposeLock(fullProposal(defaulted: [])), revision: d.revision, now: noon)
        #expect(d.deliverable.name == "Upload" && d.deliverable.defaulted == Set(DeliverableField.allCases))
    }

    @Test("Fix 3 one more thing reopens no line, bumps the revision and is kept until the next reply") func oneMoreThing() {
        var d = asking(question("q1", .promise))
        _ = d.answer(FeatureAnswer(question: "q1", chosen: [], typed: "MY promise", tookRecommendation: false, at: noon), now: noon)
        _ = d.apply(.proposeLock(fullProposal(defaulted: [])), revision: d.revision, now: noon)
        let r = d.revision, answers = d.answers
        let blank = d.more("   ", now: noon)
        #expect(!blank && d.revision == r)
        let taken = d.more("Guests keep their cart too", now: noon.addingTimeInterval(5))
        #expect(taken && d.oneMoreThing == "Guests keep their cart too" && d.revision == r + 1 && d.touchedAt == noon.addingTimeInterval(5))
        #expect(d.reopened.isEmpty && d.answers == answers && d.deliverable.promise == "Their promise")
        _ = d.apply(.question(question("q2", .outOfScope)), revision: d.revision, now: noon)
        #expect(d.oneMoreThing == nil)
        var locked = d; locked.lock(now: noon)
        let afterLock = locked.more("Anything", now: noon)
        #expect(!afterLock)
    }

    @Test("Fix 3 a proposal right after one more thing may replace answered lines it changes") func proposalAfterMore() {
        var d = asking(question("q1", .promise))
        _ = d.answer(FeatureAnswer(question: "q1", chosen: [], typed: "MY promise", tookRecommendation: false, at: noon), now: noon)
        _ = d.apply(.question(question("q2", .name)), revision: d.revision, now: noon)
        _ = d.answer(FeatureAnswer(question: "q2", chosen: [], typed: "My name", tookRecommendation: false, at: noon), now: noon)
        // Without one more thing, the proposal still writes the lines in full: it is what gets locked.
        var plain = d
        _ = plain.apply(.proposeLock(fullProposal(defaulted: [])), revision: plain.revision, now: noon)
        #expect(plain.deliverable.promise == "Their promise" && plain.deliverable.name == "Upload")
        // After it, the proposal's lines win where they differ; the rest stays his.
        _ = d.more("Guests too", now: noon)
        var proposal = fullProposal(defaulted: [])
        proposal.promise = "Promise, guests included"; proposal.name = "My name"
        _ = d.apply(.proposeLock(proposal), revision: d.revision, now: noon)
        #expect(d.deliverable.promise == "Promise, guests included" && d.deliverable.name == "My name")
        #expect(d.oneMoreThing == nil && !d.deliverable.defaulted.contains(.promise))
        // The next proposal is what gets locked, so it shows.
        var next = proposal; next.promise = "Something else"
        _ = d.apply(.proposeLock(next), revision: d.revision, now: noon)
        #expect(d.deliverable.promise == "Something else")
    }

    @Test("Fix 3 the interviewer is told about one more thing, not that he answered a question") func moreTurn() {
        var d = asking(question("q1", .promise))
        _ = d.more("Guests keep their cart too", now: noon)
        let t = interviewerTurn(more: "Guests keep their cart too", draft: d)
        #expect(t.contains("Guests keep their cart too") && t.contains("one more thing"))
        #expect(!t.contains("answered your question"))
    }

    @Test("Fix 7 the ids of created cards are kept on the draft and saved with it") func createdIDsKept() throws {
        var d = asking(question("q1", .promise))
        let r = d.revision
        d.markCreated(["D1": "CF-210", "D2": "CF-211"], now: noon)
        #expect(d.phase == .created && d.created == ["D1": "CF-210", "D2": "CF-211"] && d.revision == r + 1)
        let back = try JSONDecoder().decode(FeatureDraft.self, from: JSONEncoder().encode(d))
        #expect(back == d)
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) as? [String: Any])
        for key in ["created", "oneMoreThing", "saidEnough"] { object[key] = nil }
        let old = try JSONDecoder().decode(FeatureDraft.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.created.isEmpty && old.oneMoreThing == nil && !old.saidEnough)
    }
}

@Suite struct ProposalShowsDecidedTests {
    @Test("His short answer and the proposal's five scenarios: the panel, and the lock, get all five")
    func shortAnswerFullProposal() {
        var d = FeatureDraft(id: "f", project: "Orchard", description: "iPad", at: Date(timeIntervalSince1970: 0))
        let q = FeatureQuestion(id: "q1", text: "Which scenarios?", why: "", field: .scenarios,
                                recommended: .init(label: "Same as the Mac: move and comment"), alternatives: [])
        _ = d.apply(.question(q), revision: d.revision, now: Date(timeIntervalSince1970: 1))
        _ = d.answer(FeatureAnswer(question: "q1", chosen: ["Same as the Mac: move and comment"], tookRecommendation: true, at: Date(timeIntervalSince1970: 2)), now: Date(timeIntervalSince1970: 2))
        #expect(d.deliverable.scenarios.count == 1)
        let five = (1...5).map { AcceptanceScenario(id: "S\($0)", text: "I open X\($0), do Y, I see Z") }
        _ = d.apply(.proposeLock(DeliverableDraft(feature: "iPad", name: "Orchard for iPad", promise: "All of it", scenarios: five, runsIn: .production, defaulted: [.scenarios])),
                    revision: d.revision, now: Date(timeIntervalSince1970: 3))
        #expect(d.deliverable.scenarios == five)
        #expect(!d.deliverable.defaulted.contains(.scenarios)) // he answered it: not a default to check
    }

    @Test("Stages read plainly: no repeated environment, off stages without a made-up reason")
    func stagesLine() {
        let line = stagesText([StageChoice(kind: .local, on: true), StageChoice(kind: .dev, on: false, environment: "dev"),
                               StageChoice(kind: .prod, on: true, environment: "production")])
        #expect(line == "local, prod (production) · off: dev")
        #expect(stagesText([StageChoice(kind: .dev, on: false, reason: "no staging yet", environment: "staging")]) == "none · off: dev (staging): no staging yet")
    }

    @Test("S1 lock grava o modo PR único ligado") func lockKeepsSinglePROn() {
        var d = asking(question("q1", .promise))
        d.setSinglePR(true, now: noon)
        d.lock(now: noon)
        #expect(d.createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon).isSinglePR)
        d.deliverable.stages = defaultStageChoices(nil)
        let staged = d.createdDeliverable(rollout: nil, stageCards: [.prod: "CF-11"], settings: nil, at: noon)
        #expect(staged.singlePR == true && staged.isSinglePR)
    }

    @Test("S5 lock grava o modo PR único desligado") func lockKeepsSinglePROff() {
        var d = asking(question("q1", .promise))
        d.setSinglePR(false, now: noon)
        d.lock(now: noon)
        let made = d.createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon)
        #expect(made.singlePR == false && !made.isSinglePR)
        // A draft from before this card keeps nil through the lock.
        var old = asking(question("q1", .promise))
        old.lock(now: noon)
        #expect(old.deliverable.singlePR == nil && old.createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon).singlePR == nil)
    }

    @Test("S5 setSinglePR recusado depois do lock") func setSinglePRRefusedAfterLock() {
        var d = asking(question("q1", .promise))
        let r = d.revision
        let taken = d.setSinglePR(false, now: noon.addingTimeInterval(3))
        #expect(taken)
        #expect(d.deliverable.singlePR == false && d.revision == r + 1 && d.touchedAt == noon.addingTimeInterval(3))
        d.lock(now: noon)
        let locked = d.revision
        let refused = !d.setSinglePR(true, now: noon.addingTimeInterval(9))
        #expect(refused)
        #expect(d.deliverable.singlePR == false && d.revision == locked)
    }
}
