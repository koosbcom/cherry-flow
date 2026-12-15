import Foundation
import Testing
@testable import CherryCore

// CF-211: feature ideas sent from the iPad wait in an inbox until the Mac turns each into a New feature draft, once.
// Every sample is invented.

@Suite struct FeatureIdeasTests {
    private func inbox(_ ideas: [(String, String, String?)]) throws -> FeatureIdeas {
        var box = FeatureIdeas()
        for (i, (title, text, project)) in ideas.enumerated() {
            _ = try box.add(project: project, title: title, idea: text, device: "ipad-a", at: ago(Double(10 - i)))
        }
        return box
    }

    @Test("CF-211 importIdeas makes one draft per new idea, titled, with the idea as its first answer")
    func importsEachIdea() throws {
        var box = try inbox([("Saved carts", "Keep the cart across devices.", "Storefront"), ("Dark receipts", "Receipts in dark mode.", nil)])
        var drafts = FeatureDrafts()
        let titles = importIdeas(&box, into: &drafts, now: noon)
        #expect(titles == ["Saved carts", "Dark receipts"])
        #expect(drafts.drafts.count == 2)
        let carts = try #require(drafts.active.first { $0.deliverable.feature == "Saved carts" })
        #expect(carts.description == "Keep the cart across devices.")
        #expect(carts.project == "Storefront")
        #expect(carts.touchedAt == noon)
        #expect(carts.phase == .deliverable && carts.revision == 0 && carts.asked.isEmpty)
        let dark = try #require(drafts.active.first { $0.deliverable.feature == "Dark receipts" })
        #expect(dark.description == "Receipts in dark mode.")
        #expect(box.ideas.filter { !$0.imported }.isEmpty)
    }

    @Test("CF-211 importIdeas twice makes no second draft")
    func importsOnce() throws {
        var box = try inbox([("Saved carts", "Keep the cart across devices.", "Storefront")])
        var drafts = FeatureDrafts()
        #expect(importIdeas(&box, into: &drafts, now: noon) == ["Saved carts"])
        let first = drafts
        #expect(importIdeas(&box, into: &drafts, now: noon.addingTimeInterval(60)).isEmpty)
        #expect(drafts == first)
        // A new idea after that is still taken, alone.
        _ = try box.add(project: nil, title: "Gift notes", idea: "A note with a gift.", device: "ipad-a", at: noon)
        #expect(importIdeas(&box, into: &drafts, now: noon) == ["Gift notes"])
        #expect(drafts.drafts.count == 2)
    }

    @Test("CF-211 add refuses an empty or 121-character title and an 8,001-character idea")
    func validates() throws {
        var box = FeatureIdeas()
        #expect(throws: FeatureIdeaError.self) { try box.add(project: nil, title: "  ", idea: "x", device: "ipad-a", at: noon) }
        #expect(throws: FeatureIdeaError.self) { try box.add(project: nil, title: String(repeating: "t", count: 121), idea: "x", device: "ipad-a", at: noon) }
        #expect(throws: FeatureIdeaError.self) { try box.add(project: nil, title: "Fine", idea: String(repeating: "i", count: 8_001), device: "ipad-a", at: noon) }
        #expect(box.ideas.isEmpty)
        let ok = try box.add(project: " ", title: String(repeating: "t", count: 120), idea: String(repeating: "i", count: 8_000), device: "ipad-a", at: noon)
        #expect(ok.project == nil && !ok.imported && ok.device == "ipad-a")
        #expect(box.ideas.count == 1)
    }

    @Test("CF-211 lengths are counted as sent: trailing spaces don't sneak past the limits, and a long project is fine")
    func countsAsSent() throws {
        var box = FeatureIdeas()
        #expect(throws: FeatureIdeaError.self) { try box.add(project: nil, title: String(repeating: "t", count: 120) + " ", idea: "x", device: "ipad-a", at: noon) }
        #expect(throws: FeatureIdeaError.self) { try box.add(project: nil, title: "Fine", idea: String(repeating: "i", count: 8_000) + " ", device: "ipad-a", at: noon) }
        #expect(box.ideas.isEmpty)
        let long = String(repeating: "p", count: 300)
        #expect(try box.add(project: long, title: "Fine", idea: "x", device: "ipad-a", at: noon).project == long)
    }

    @Test("CF-211 the idea is the draft's first text exactly as sent, an empty one too")
    func keepsIdeaText() throws {
        var box = FeatureIdeas()
        try box.add(project: nil, title: " Spaced ", idea: "  Keep my spacing.\n", device: "ipad-a", at: noon)
        try box.add(project: nil, title: "Only a title", idea: "", device: "ipad-a", at: noon)
        #expect(box.ideas.map(\.idea) == ["  Keep my spacing.\n", ""])
        var drafts = FeatureDrafts()
        _ = importIdeas(&box, into: &drafts, now: noon)
        #expect(Set(drafts.drafts.values.map(\.description)) == ["  Keep my spacing.\n", ""])
        #expect(Set(drafts.drafts.values.map(\.deliverable.feature)) == ["Spaced", "Only a title"])
    }

    @Test("CF-211 an idea already drafted on another board is only marked, never drafted twice")
    func draftedElsewhere() throws {
        var box = FeatureIdeas()
        let saved = try box.add(project: nil, title: "Saved carts", idea: "x", device: "ipad-a", at: noon)
        try box.add(project: nil, title: "Gift notes", idea: "y", device: "ipad-a", at: noon)
        var drafts = FeatureDrafts()
        #expect(importIdeas(&box, into: &drafts, now: noon, drafted: [saved.id]) == ["Gift notes"])
        #expect(drafts.draft(saved.id) == nil && drafts.drafts.count == 1)
        #expect(box.ideas.filter { !$0.imported }.isEmpty)
    }

    @Test("CF-211 featureDraftIDs reads every board's drafts file, skips files kept aside, and gives no answer when one can't be read")
    func draftIDsAcrossBoards() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-ideas-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var a = FeatureDrafts(), b = FeatureDrafts()
        a.save(FeatureDraft(id: "one", project: "Storefront", description: "x", at: noon))
        b.save(FeatureDraft(id: "two", project: "Garden", description: "y", at: noon))
        try saveFeatureDrafts(a, to: featureDraftsFile(folder: dir, board: "Shop"))
        try saveFeatureDrafts(b, to: featureDraftsFile(folder: dir, board: "Home"))
        try Data("nonsense".utf8).write(to: dir.appendingPathComponent("feature-drafts-Old.unreadable-1.json"))
        #expect(featureDraftIDs(in: dir) == ["one", "two"])
        // A board's file that can't be understood: nobody can tell what it holds, so there is no answer and the ideas wait.
        try Data("half a write".utf8).write(to: featureDraftsFile(folder: dir, board: "Home"))
        #expect(featureDraftIDs(in: dir) == nil)
    }

    @Test("CF-211 an imported draft's interview has not started, whatever its title, files or renames")
    func interviewStarted() throws {
        var box = FeatureIdeas()
        try box.add(project: "Storefront", title: "Saved carts", idea: "x", device: "ipad-a", at: noon)
        var drafts = FeatureDrafts()
        _ = importIdeas(&box, into: &drafts, now: noon)
        var d = try #require(drafts.active.first)
        #expect(!d.interviewStarted)
        d.rename(feature: "Carts everywhere", existing: [], now: noon)
        d.revision += 3 // as attaching files does
        #expect(!d.interviewStarted)
        d.apply(.started(feature: "Carts", size: .medium), revision: d.revision, now: noon)
        #expect(d.interviewStarted)
    }

    @Test("CF-211 matchProject: an exact name wins, a loose match must be the only one")
    func matchesProject() {
        #expect(matchProject("Café", in: ["Cafe", "Café"]) == "Café")
        #expect(matchProject("Cafe", in: ["Cafe", "Café"]) == "Cafe")
        #expect(matchProject("CAFE", in: ["Cafe", "Café"]) == nil) // two loose matches: he picks
        #expect(matchProject("storefront", in: ["Storefront", "Garden"]) == "Storefront")
        #expect(matchProject("Orchard", in: ["Storefront", "Garden"]) == nil)
        #expect(matchProject("", in: ["Storefront"]) == nil)
    }

    @Test("CF-211 the inbox file is written 0600 and read back")
    func fileRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-ideas-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = featureIdeasFile(folder: dir)
        #expect(try loadFeatureIdeas(from: file).ideas.isEmpty)
        let id = try changeFeatureIdeas(file) { box in try box.add(project: nil, title: "Gift notes", idea: "A note.", device: "mac", at: noon).id }
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try loadFeatureIdeas(from: file).ideas.map(\.id) == [id])
    }

    // CF-289: drafts from ideas start with the single PR switch on, like ones started on the Mac.
    @Test("S1 rascunho vindo de ideia nasce com PR único ligado") func ideaDraftSinglePROn() throws {
        var box = FeatureIdeas()
        try box.add(project: "Storefront", title: "Saved carts", idea: "Keep the cart.", device: "ipad-a", at: noon)
        var drafts = FeatureDrafts()
        _ = importIdeas(&box, into: &drafts, now: noon)
        let d = try #require(drafts.active.first)
        #expect(d.deliverable.singlePR == true)
    }

    @Test("S1 rascunho já iniciado sem o campo continua sem ele") func startedDraftKeepsNil() {
        var d = FeatureDraft(id: "d1", project: "Storefront", description: "x", at: noon)
        d.apply(.started(feature: "Carts", size: .medium), revision: d.revision, now: noon)
        #expect(d.interviewStarted && d.deliverable.singlePR == nil)
        applySinglePRDefault(&d)
        #expect(d.deliverable.singlePR == nil)
        // An unstarted draft that already has a value keeps it.
        var off = FeatureDraft(id: "d2", project: "Storefront", description: "x", at: noon)
        off.setSinglePR(false, now: noon)
        applySinglePRDefault(&off)
        #expect(off.deliverable.singlePR == false)
    }
}
