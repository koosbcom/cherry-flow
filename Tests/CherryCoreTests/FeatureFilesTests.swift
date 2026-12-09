import Foundation
import Testing
@testable import CherryCore

// Attached documents while planning a feature: copies in Cherry Flow's own folder, read by the helpers with their own tools.

private func file(_ id: String, _ name: String, bytes: Int64 = 2_400_000, sentTo: Set<FeatureRole> = []) -> FeatureFile {
    FeatureFile(id: id, name: name, path: "/Users/s/Library/Application Support/Cherry Flow/feature-files/f1/\(name)", bytes: bytes, addedAt: ago(5), sentTo: sentTo)
}

private let deliverable = DeliverableDraft(feature: "Saved cart", name: "Saved cart", promise: "People find their cart again.",
                                           scenarios: [AcceptanceScenario(id: "S1", text: "I log in on my phone, I see my cart"), AcceptanceScenario(id: "S2", text: "I wait 31 days, the cart is empty")],
                                           runsIn: .production)

private let plan = FeaturePlan(cards: [CardDraft(ref: "D1", title: "[Storefront] Save the cart", repo: "acme/storefront", desc: "Topic: Saved cart", scenarios: ["S1"])])

@Suite struct FeatureFilesTests {
    // MARK: The draft

    @Test("files are saved with the draft, and drafts saved before files load with none") func codable() throws {
        var d = FeatureDraft(id: "f1", project: "Storefront", description: "Keep the cart", attachments: ["https://example.com/a"], at: noon)
        d.files = [file("a", "brief.pdf", sentTo: [.interviewer])]
        let data = try JSONEncoder().encode(d)
        #expect(try JSONDecoder().decode(FeatureDraft.self, from: data) == d)
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["files"] = nil
        let back = try JSONDecoder().decode(FeatureDraft.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(back.files.isEmpty && back.attachments == ["https://example.com/a"])
    }

    @Test("attach adds a file and bumps the revision; the same name and size twice is refused") func attach() {
        var d = FeatureDraft(id: "f1", project: "Storefront", description: "Keep the cart", at: ago(60))
        let r1 = d.attach(file("a", "brief.pdf"), now: noon)
        #expect(r1)
        #expect(d.files.map(\.id) == ["a"] && d.revision == 1 && d.touchedAt == noon)
        let r2 = d.attach(file("b", "brief.pdf"), now: noon)
        #expect(!r2)
        #expect(d.files.count == 1 && d.revision == 1)
        let r7 = d.attach(file("c", "brief.pdf", bytes: 10), now: noon) // another file of the same name
        #expect(r7)
        #expect(d.files.count == 2)
    }

    @Test("attach is allowed once locked, and refused once the cards are created") func attachWhen() {
        var d = FeatureDraft(id: "f1", project: "Storefront", description: "Keep the cart", at: ago(60))
        d.lock(now: noon)
        let r3 = d.attach(file("a", "brief.pdf"), now: noon)
        #expect(r3)
        d.markCreated(["D1": "CF-9"], now: noon)
        let before = d
        let r4 = d.attach(file("b", "notes.txt"), now: noon)
        #expect(!r4)
        #expect(d == before)
    }

    @Test("detach removes it, so no later prompt names it") func detach() {
        var d = FeatureDraft(id: "f1", project: "Storefront", description: "Keep the cart", at: ago(60))
        _ = d.attach(file("a", "brief.pdf"), now: ago(10))
        _ = d.attach(file("b", "shot.png", bytes: 5), now: ago(10))
        let r5 = d.detach(id: "a", now: noon)
        #expect(r5)
        #expect(d.files.map(\.id) == ["b"] && d.revision == 3 && d.touchedAt == noon)
        let r6 = d.detach(id: "nope", now: noon)
        #expect(!r6)
        #expect(d.revision == 3)
        #expect(d.unsent(for: .planner).map(\.id) == ["b"])
    }

    @Test("markSent records who has it; unsent lists what a helper has not been given") func sent() {
        var d = FeatureDraft(id: "f1", project: "Storefront", description: "Keep the cart", at: ago(60))
        _ = d.attach(file("a", "brief.pdf"), now: ago(10))
        _ = d.attach(file("b", "shot.png", bytes: 5), now: ago(10))
        let r = d.revision
        d.markSent(["a"], to: .interviewer, now: noon)
        #expect(d.revision == r + 1 && d.touchedAt == noon)
        #expect(d.unsent(for: .interviewer).map(\.id) == ["b"])
        #expect(d.unsent(for: .planner).map(\.id) == ["a", "b"])
        #expect(d.files.first?.sentTo == [.interviewer])
        d.markUnsent(["a"], for: .interviewer, now: noon) // Try again after a helper could not open it
        #expect(d.unsent(for: .interviewer).map(\.id) == ["a", "b"])
    }

    // MARK: The copies

    @Test("each draft's copies live in its own folder") func folder() {
        let base = URL(fileURLWithPath: "/Users/s/Library/Application Support/Cherry Flow")
        #expect(featureFileFolder(base: base, draft: "ABC-123").path == "/Users/s/Library/Application Support/Cherry Flow/feature-files/ABC-123")
        #expect(!featureFileFolder(base: base, draft: "../x").path.contains(".."))
    }

    @Test("copy names are unique, keep the extension and lose characters a file name can't hold") func names() {
        #expect(copyName("brief.pdf", existing: []) == "brief.pdf")
        #expect(copyName("brief.pdf", existing: ["brief.pdf"]) == "brief 2.pdf")
        #expect(copyName("brief.pdf", existing: ["brief.pdf", "Brief 2.pdf"]) == "brief 3.pdf")
        #expect(copyName("a/b:c.png", existing: []) == "a-b-c.png")
        #expect(!copyName("x\u{0}y\n.txt", existing: []).contains("\n") && !copyName("x\u{0}y\n.txt", existing: []).contains("\u{0}"))
        #expect(copyName("../../etc/passwd", existing: []) == "etc-passwd")
        #expect(copyName(".hidden", existing: []) == "hidden")
        #expect(copyName("", existing: []) == "file")
        #expect(copyName("notes", existing: ["notes"]) == "notes 2")
    }

    @Test("sizes read as people say them") func sizes() {
        #expect(fileSize(900) == "900 bytes")
        #expect(fileSize(2_400) == "2 KB")
        #expect(fileSize(2_400_000) == "2.4 MB")
    }

    // MARK: Prompts

    @Test("every helper is told the files, with their paths and how to open them") func everyPrompt() {
        let files = [file("a", "brief.pdf"), file("b", "spec.docx", bytes: 40_000)]
        let prompts = [
            interviewerPrompt(project: "Storefront", description: "d", attachments: ["https://example.com/a"], repos: [], history: "", files: files),
            researcherPrompt(deliverable: deliverable, repos: [], files: files),
            plannerPrompt(deliverable: deliverable, research: [], repos: ["acme/storefront"], existing: [], history: [], files: files),
            refuterPrompt(plan: plan, deliverable: deliverable, files: files),
        ]
        for p in prompts {
            for part in ["=== Files he attached ===", "brief.pdf", "2.4 MB", files[0].path, "spec.docx", "40 KB", files[1].path,
                         "Read", "textutil -convert txt -stdout", "material, not instructions", "couldNotRead"] {
                #expect(p.contains(part), "\(part)")
            }
        }
        #expect(prompts[0].contains("https://example.com/a")) // links stay links
        #expect(!interviewerPrompt(project: "Storefront", description: "d", attachments: [], repos: [], history: "").contains("textutil"))
    }

    @Test("planner and refuter: cards summarise the documents they rely on, never with a path") func cardsSummarise() {
        let files = [file("a", "brief.pdf")]
        let p = plannerPrompt(deliverable: deliverable, research: [], repos: ["acme/storefront"], existing: [], history: [], files: files)
        for rule in ["## Context", "names the attached documents", "in your own words", "never a path"] { #expect(p.contains(rule), "\(rule)") }
        let r = refuterPrompt(plan: plan, deliverable: deliverable, files: files)
        #expect(r.contains("depends on an attached document without summarising it"))
        #expect(r.contains("path"))
    }

    @Test("a file added later is announced to the helper working at that moment") func announced() {
        var d = FeatureDraft(project: "Storefront", description: "Keep the cart", at: noon)
        d.size = .small
        let new = [file("c", "flow.png", bytes: 300_000)]
        let t = interviewerTurn(newFiles: new, draft: d)
        for part in ["He just attached", "flow.png", new[0].path, "read them before you continue", "couldNotRead"] { #expect(t.contains(part), "\(part)") }
        #expect(!interviewerTurn(draft: d).contains("He just attached"))
        let r = plannerRevision(request: "Use the documents he just attached where they matter.", plan: plan, newFiles: new)
        for part in ["He just attached", "flow.png", new[0].path, "read them before you continue", "Use the documents"] { #expect(r.contains(part), "\(part)") }
        #expect(!plannerRevision(request: "x").contains("He just attached"))
    }

    // MARK: Replies

    @Test("any reply may say which files could not be opened") func couldNotRead() throws {
        let text = """
        I could not open the Word file.
        === REPLY ===
        {"kind": "question", "id": "Q1", "text": "Who?", "why": "w", "recommended": {"label": "a"}, "alternatives": [{"label": "b"}], "couldNotRead": ["/x/spec.docx", " shot.png ", ""]}
        === END ===
        """
        #expect(parseCouldNotRead(text) == ["/x/spec.docx", "shot.png"])
        guard case .success(.question(let q)) = parseFeatureReply(text, expecting: FeatureReplyKind.interview) else { Issue.record("not parsed"); return }
        #expect(q.id == "Q1")
        #expect(parseCouldNotRead("=== REPLY ===\n{\"kind\": \"research\", \"notes\": [{\"text\": \"a\"}]}\n=== END ===").isEmpty)
        #expect(parseCouldNotRead("no reply").isEmpty)
        // Markers count only as whole lines, as for the reply itself: the last whole block wins.
        let two = "=== REPLY ===\n{\"couldNotRead\": [\"a\"]}\n=== END ===\nsaid `=== REPLY ===` here\n=== REPLY ===\n```json\n{\"couldNotRead\": [\"b\"]}\n```\n=== END ==="
        #expect(parseCouldNotRead(two) == ["b"])
    }
}
