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
}
