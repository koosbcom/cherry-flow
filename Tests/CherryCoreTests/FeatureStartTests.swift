import Foundation
import Testing
@testable import CherryCore

@Suite struct FeatureStartTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Links pulled from the description (UI3 C5)

    @Test("UI3.C5 links are pulled from the text, in order, once each") func linksFromText() {
        let text = "See https://example.com/a and http://x.org/b?c=1.\nAgain https://example.com/a, then (https://y.dev/z)"
        #expect(linksIn(text) == ["https://example.com/a", "http://x.org/b?c=1", "https://y.dev/z"])
    }

    @Test("UI3.C5 text without links has none") func noLinks() {
        #expect(linksIn("Saved carts for signed-in shoppers. ftp://old.example is not a web link").isEmpty)
        #expect(linksIn("").isEmpty)
    }

    @Test("UI3.C5 the ✕ on a link chip takes the link out of the text") func removeLink() {
        let text = "Like https://a.com/x does.\nAlso https://b.com"
        #expect(removingLink("https://a.com/x", from: text) == "Like does.\nAlso https://b.com")
        #expect(removingLink("https://b.com", from: text) == "Like https://a.com/x does.\nAlso")
        #expect(linksIn(removingLink("https://a.com/x", from: "https://a.com/x https://a.com/x")).isEmpty)
    }

    @Test("UI3.C5 a dropped link is added to the text on a line of its own, once") func addLink() {
        #expect(addingLink("https://a.com", to: "Saved carts") == "Saved carts\nhttps://a.com")
        #expect(addingLink("https://a.com", to: "") == "https://a.com")
        #expect(addingLink("https://a.com", to: "See https://a.com") == "See https://a.com")
    }

    // MARK: The start form lives in the model, so Esc keeps it (UI3 C2)

    @Test("UI3.C2 the start form is ready with a project and some text") func formReady() {
        var form = FeatureStartForm(project: "Storefront")
        #expect(!form.ready)
        form.text = "   \n"
        #expect(!form.ready)
        form.text = "Saved carts"
        #expect(form.ready)
        form.project = ""
        #expect(!form.ready)
    }

    @Test("UI3.C2 the form's links are the ones in its text") func formLinks() {
        let form = FeatureStartForm(project: "Storefront", text: "Like https://a.com/x does")
        #expect(form.links == ["https://a.com/x"])
    }

    @Test("UI3.C2 an untouched form is empty; text or a file is something to keep") func formEmpty() {
        #expect(FeatureStartForm(project: "Storefront").isEmpty)
        #expect(!FeatureStartForm(project: "Storefront", text: "x").isEmpty)
        var f = FeatureStartForm(project: "Storefront")
        f.files = [FeatureFile(name: "a.pdf", path: "/tmp/a.pdf", bytes: 3, addedAt: now)]
        #expect(!f.isEmpty)
    }

    @Test("UI3.C2 each new form has its own draft id, so its files get their own folder") func formIDs() {
        #expect(FeatureStartForm(project: "A").id != FeatureStartForm(project: "A").id)
    }

    // MARK: Draft rows (UI3 C7)

    func draft(_ phase: FeaturePhase, touched minutesAgo: Double) -> FeatureDraft {
        var d = FeatureDraft(project: "Storefront", description: "Saved carts", at: now.addingTimeInterval(-minutesAgo * 60))
        d.phase = phase
        if phase != .deliverable { d.locked = true }
        return d
    }

    @Test("UI3.C7 a draft row says where the draft stands and when it was touched") func draftRows() {
        #expect(draftStatus(draft(.deliverable, touched: 180), now: now) == "Answering questions · 3h ago")
        #expect(draftStatus(draft(.research, touched: 5), now: now) == "Planning · 5m ago")
        #expect(draftStatus(draft(.cards, touched: 5), now: now) == "Planning · 5m ago")
        #expect(draftStatus(draft(.check, touched: 5), now: now) == "Planning · 5m ago")
        #expect(draftStatus(draft(.review, touched: 60 * 50), now: now) == "Ready to review · 2d ago")
        #expect(draftStatus(draft(.created, touched: 0), now: now) == "Created · just now")
    }
}
