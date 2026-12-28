import Foundation
import Testing
@testable import CherryCore

// CF-632: what the dev stage's test link panel shows, from the stage, the pins pinned now and whether environment.json exists.
// Every sample is invented.

@Suite struct TestLinkScreenTests {
    static let pins = ["acme/shop@1111111", "acme/api@2222222"]
    static let linkID = "abcdefghijklmnopqrstuvwxyz"

    func link(_ state: TestLinkState, pins: [String] = TestLinkScreenTests.pins, readyAfter minutes: Double? = nil,
              cost: TestLinkCost = .pending, failure: String? = nil) -> TestLink {
        var l = TestLink(id: Self.linkID, url: "https://\(Self.linkID).preview.example.com", mode: .link, pins: pins, createdAt: ago(60))
        l.state = state
        if let minutes { l.readyAt = l.deployedAt.addingTimeInterval(minutes * 60) }
        l.cost = cost; l.failure = failure
        return l
    }

    func dev(_ link: TestLink?, decided: StageDecision? = nil) -> Stage {
        var s = Stage(kind: .dev, environment: "dev", card: "C1", decided: decided)
        s.testLink = link
        return s
    }

    func screen(_ stage: Stage, pins: [String] = TestLinkScreenTests.pins, env: Bool = true, work: TestLinkWork? = nil,
                error: String? = nil) -> TestLinkScreen? {
        testLinkScreen(stage, currentPins: pins, hasEnvironment: env, now: noon, work: work, error: error)
    }

    // MARK: states and buttons

    @Test("CF-632 no link: only the Deploy test link button") func noLink() throws {
        let s = try #require(screen(dev(nil)))
        #expect(s.status == .none)
        #expect(s.actions == [.deploy])
        #expect(!s.isError && !s.polls && s.hint == nil)
    }

    @Test("CF-632 building: Building… with the time since the deploy started, no buttons, polled") func building() throws {
        let s = try #require(screen(dev(link(.building))))
        #expect(s.status == .building(elapsed: 3600))
        #expect(s.actions.isEmpty)
        #expect(s.polls && !s.isError)
    }

    @Test("CF-632 ready: copyable link, expiry, Extend, Delete and Open") func ready() throws {
        let s = try #require(screen(dev(link(.ready, readyAfter: 12))))
        #expect(s.status == .ready)
        #expect(s.actions == [.copy, .open, .extend, .delete])
        #expect(s.url == "https://\(Self.linkID).preview.example.com")
        #expect(s.expiresAt == ago(60).addingTimeInterval(TestLinkExpiry.default.seconds))
        #expect(s.timeToReady.map { $0.rounded() } == TimeInterval(12 * 60))
        #expect(s.cost == .pending)
        #expect(!s.stale && !s.polls && !s.isError && s.notes.isEmpty)
    }

    @Test("CF-632 ready at its 7-day cap: no Extend") func readyAtCap() throws {
        var l = link(.ready, readyAfter: 5)
        l.expiresAt = l.maxExpiresAt
        #expect(try #require(screen(dev(l))).actions == [.copy, .open, .delete])
    }

    @Test("CF-632 new pinned commits mark the link stale and offer Redeploy") func stale() throws {
        let s = try #require(screen(dev(link(.ready, readyAfter: 5)), pins: ["acme/shop@3333333", "acme/api@2222222"]))
        #expect(s.stale)
        #expect(s.actions.contains(.redeploy))
        #expect(!s.isError)
        // The same commits in another order are not new.
        let same = try #require(screen(dev(link(.ready, readyAfter: 5)), pins: Self.pins.reversed()))
        #expect(!same.stale && !same.actions.contains(.redeploy))
    }

    @Test("CF-632 failed: the reason and Try again") func failed() throws {
        let s = try #require(screen(dev(link(.failed, failure: "The build failed: npm ci exited 1."))))
        #expect(s.status == .failed(reason: "The build failed: npm ci exited 1."))
        #expect(s.actions.contains(.retry))
        #expect(s.isError)
    }

    @Test("CF-632 deleteFailed shows the reason and Try again") func deleteFailed() throws {
        let s = try #require(screen(dev(link(.deleteFailed, failure: "The stack could not be removed: access denied."), decided: .approved)))
        #expect(s.status == .deleteFailed(reason: "The stack could not be removed: access denied."))
        #expect(s.actions == [.retry])
        #expect(s.isError)
    }

    @Test("CF-632 deleting is polled and offers nothing; deleted reads Deleted") func deletingAndDeleted() throws {
        let deleting = try #require(screen(dev(link(.deleting), decided: .approved)))
        #expect(deleting.status == .deleting && deleting.actions.isEmpty && deleting.polls)
        let deleted = try #require(screen(dev(link(.deleted), decided: .approved)))
        #expect(deleted.status == .deleted && deleted.actions.isEmpty && !deleted.polls)
        // Deleted while the stage is still open: he may deploy a new one.
        #expect(try #require(screen(dev(link(.deleted)))).actions == [.deploy])
    }

    @Test("CF-632 a deploy that failed before any link existed shows its sentence and Try again") func deployError() throws {
        let s = try #require(screen(dev(nil), error: "Could not upload shop.zip to the artifacts bucket: access denied."))
        #expect(s.status == .failed(reason: "Could not upload shop.zip to the artifacts bucket: access denied."))
        #expect(s.actions == [.retry])
        #expect(s.isError)
    }

    @Test("CF-632 while a deploy runs the panel reads Building… from when it started") func deployInFlight() throws {
        let s = try #require(screen(dev(nil), work: TestLinkWork(kind: .deploy, since: ago(2))))
        #expect(s.status == .building(elapsed: 120))
        #expect(s.actions.isEmpty)
        let extending = try #require(screen(dev(link(.ready, readyAfter: 5)), work: TestLinkWork(kind: .extend, since: ago(1))))
        #expect(extending.status == .ready && extending.actions == [.copy, .open])
    }

    // MARK: targets

    @Test("CF-632 25 min and US$ 12 give notes, never an error") func overTargets() throws {
        let s = try #require(screen(dev(link(.ready, readyAfter: 25, cost: .estimated(12)))))
        #expect(s.notes == [.slowToReady(minutes: 25, target: 20), .overCost(usd: 12, target: 10)])
        #expect(!s.isError)
        #expect(s.status == .ready)
        let within = try #require(screen(dev(link(.ready, readyAfter: 19, cost: .final(9.5)))))
        #expect(within.notes.isEmpty)
    }

    // MARK: environment and visibility

    @Test("CF-632 without environment.json there is no button, only the env setup hint") func noEnvironment() throws {
        let s = try #require(screen(dev(nil), env: false))
        #expect(!s.actions.contains(.deploy))
        #expect(s.actions.isEmpty)
        #expect(s.hint == .runEnvSetup)
        // A link already made can still be copied and opened.
        let ready = try #require(screen(dev(link(.ready, readyAfter: 5)), pins: ["acme/shop@3333333"], env: false))
        #expect(ready.actions == [.copy, .open] && ready.hint == .runEnvSetup && !ready.polls)
    }

    @Test("CF-632 no pins yet: no Deploy button, a hint instead") func noPins() throws {
        let s = try #require(screen(dev(nil), pins: []))
        #expect(s.actions.isEmpty && s.hint == .noPins)
    }

    @Test("CF-632 only the dev stage has a panel; a decided dev stage with no link has none") func onlyDev() {
        #expect(screen(Stage(kind: .local)) == nil)
        #expect(screen(Stage(kind: .prod, environment: "production")) == nil)
        #expect(screen(dev(nil, decided: .approved)) == nil)
    }

    // MARK: delete on approval

    @Test("CF-632 approving dev deletes a building, ready or failed link") func deleteOnApprovalLive() {
        #expect(testLinkToDeleteOnApproval(dev(link(.ready))) == Self.linkID)
        #expect(testLinkToDeleteOnApproval(dev(link(.building))) == Self.linkID)
        #expect(testLinkToDeleteOnApproval(dev(link(.failed))) == Self.linkID)
    }

    @Test("CF-632 nothing to delete: no link, already going, local or prod") func deleteOnApprovalNone() {
        #expect(testLinkToDeleteOnApproval(dev(nil)) == nil)
        #expect(testLinkToDeleteOnApproval(dev(link(.deleted))) == nil)
        #expect(testLinkToDeleteOnApproval(dev(link(.deleting))) == nil)
        #expect(testLinkToDeleteOnApproval(dev(link(.deleteFailed))) == nil)
        var local = Stage(kind: .local); local.testLink = link(.ready)
        var prod = Stage(kind: .prod, environment: "production"); prod.testLink = link(.ready)
        #expect(testLinkToDeleteOnApproval(local) == nil)
        #expect(testLinkToDeleteOnApproval(prod) == nil)
    }

    // MARK: the book

    func deliverable(_ link: TestLink? = nil, decided: StageDecision? = nil) -> Deliverable {
        var d = Deliverable(id: "d1", project: "Shop", feature: "Checkout", name: "Checkout")
        d.stages = [Stage(kind: .local, decided: .approved), dev(link, decided: decided), Stage(kind: .prod, environment: "production")]
        return d
    }

    @Test("CF-632 a deploy or redeploy puts its link on the open dev stage, replacing the old one") func record() {
        var d = deliverable(link(.deleting))
        var fresh = link(.building); fresh.id = "zyxwvutsrqponmlkjihgfedcba"
        let r1 = d.recordTestLink(fresh)
        #expect(r1)
        #expect(d.stages[1].testLink?.id == fresh.id)
        var decided = deliverable(nil, decided: .approved)
        let r2 = decided.recordTestLink(fresh)
        #expect(!r2)
        #expect(decided.stages[1].testLink == nil)
    }

    @Test("CF-632 an extend moves the expiry, never past the cap, only for the same id") func setExpiry() {
        var d = deliverable(link(.ready))
        let l = link(.ready)
        let r3 = d.setTestLinkExpiry(id: Self.linkID, to: l.expiresAt.addingTimeInterval(3600))
        #expect(r3)
        #expect(d.stages[1].testLink?.expiresAt == l.expiresAt.addingTimeInterval(3600))
        let r4 = d.setTestLinkExpiry(id: Self.linkID, to: l.maxExpiresAt.addingTimeInterval(3600))
        #expect(r4)
        #expect(d.stages[1].testLink?.expiresAt == l.maxExpiresAt)
        let r5 = d.setTestLinkExpiry(id: "other", to: noon)
        #expect(!r5)
    }

    @Test("CF-632 a failed delete shows on the stage with its reason") func deleteFailure() {
        var d = deliverable(link(.ready), decided: .approved)
        d.markTestLinkDeleting(now: noon)
        let r6 = d.markTestLinkDeleteFailed(id: Self.linkID, reason: "The reaper could not be started.", now: noon)
        #expect(r6)
        #expect(d.stages[1].testLink?.state == .deleteFailed)
        #expect(d.stages[1].testLink?.failure == "The reaper could not be started.")
    }

    // MARK: the vault event

    @Test("CF-632 the vault event carries time to ready, cost and access, never an address") func vaultEvent() {
        var l = link(.deleting, readyAfter: 14, cost: .estimated(3.2))
        l.mode = .emails; l.emailCount = 3
        let e = testLinkDeletedEvent(deliverable(l), link: l, failure: nil, at: noon)
        let text = e.changes.map { "\($0)" }.joined()
        #expect(text.contains("Time to ready: 14 min"))
        #expect(text.contains("Cost: US$ 3.20 (estimated)"))
        #expect(text.contains("Access: e-mail list (3)"))
        #expect(!text.contains("@"))
        #expect(e.id == "testlink/d1/\(Self.linkID)/deleted")
        let failed = testLinkDeletedEvent(deliverable(l), link: l, failure: "access denied", at: noon)
        #expect("\(failed.changes)".contains("Delete failed: access denied"))
        #expect(failed.id == "testlink/d1/\(Self.linkID)/delete-failed")
    }

    // MARK: e-mails saved per project

    @Test("CF-632 e-mails are trimmed, lowercased and deduplicated") func normalize() {
        #expect(normalizedTestLinkEmails(" Ana@Example.com, bia@example.com\nana@example.com;; ") == ["ana@example.com", "bia@example.com"])
    }

    @Test("CF-632 the e-mail list is saved per project under Application Support and read back") func emailFile() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("cf632-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(loadTestLinkEmails(support: support, project: "Shop") == [])
        try saveTestLinkEmails(["Ana@Example.com ", "ana@example.com", "bia@example.com"], support: support, project: "Shop")
        let file = testLinkEmailsFile(support: support, project: "Shop")
        #expect(file.deletingLastPathComponent().lastPathComponent == "test-link-emails")
        #expect(file.lastPathComponent == "Shop.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect(object?["emails"] as? [String] == ["ana@example.com", "bia@example.com"])
        #expect(loadTestLinkEmails(support: support, project: "Shop") == ["ana@example.com", "bia@example.com"])
        #expect(loadTestLinkEmails(support: support, project: "Other") == [])
        // A project name never climbs out of the folder.
        #expect(testLinkEmailsFile(support: support, project: "../x").deletingLastPathComponent().lastPathComponent == "test-link-emails")
        // An unreadable file reads as no list.
        try Data("not json".utf8).write(to: file)
        #expect(loadTestLinkEmails(support: support, project: "Shop") == [])
    }

    @Test("CF-632 environment.json decides whether the button shows") func environmentFile() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("cf632-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(!testLinkEnvironmentExists(support: support))
        let file = support.appendingPathComponent("test-link/environment.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: file)
        #expect(testLinkEnvironmentExists(support: support))
    }
}
