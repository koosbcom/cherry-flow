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
        var d = deliverable(link(.deleted, cost: .final(1)))
        var fresh = link(.building); fresh.id = "zyxwvutsrqponmlkjihgfedcba"
        let r1 = d.recordTestLink(fresh, now: noon)
        #expect(r1)
        #expect(d.stages[1].testLink?.id == fresh.id)
        // A deleted link whose cost is final is gone: nothing is left to follow.
        #expect((d.stages[1].outgoingTestLinks ?? []).isEmpty)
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
        #expect(file.lastPathComponent == "%53hop.json")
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

    // MARK: verifier round 1

    /// A book whose dev stage waits for him, with `link` on it.
    func bookAwaitingDev(_ link: TestLink) -> (DeliverableBook, String) {
        let settings = ProjectSettings(stages: [.local, .dev, .prod], devName: "staging", devURL: "https://staging.example.com", prodName: "production", prodURL: "https://example.com")
        let draft = DeliverableDraft(feature: "Checkout", name: "Checkout", promise: "People pay.", stages: defaultStageChoices(settings))
        let d = Deliverable(draft: draft, project: "Shop", rollout: nil, estimate: nil, at: noon,
                            stageCards: [.local: "CF-10", .dev: "CF-12", .prod: "CF-13"], settings: settings)
        var book = DeliverableBook(); _ = book.save(d, board: [], dispatcher: DispatcherData())
        let id = book.deliverables[0].id
        let cards: [String: CardStage] = ["CF-10": .done, "CF-12": .needsYou, "CF-13": .resting]
        _ = book.look(cards.sorted { $0.key < $1.key }.map { card, stage in
            FeatureCard(id: card, project: "Shop", feature: "Checkout", seen: SeenCard(title: card, shortLink: card, stage: stage, started: stage != .resting))
        }, dispatcher: DispatcherData())
        book.change(id) { $0.stages[1].testLink = link }
        return (book, id)
    }

    static let otherID = "zyxwvutsrqponmlkjihgfedcba"

    @Test("CF-632 F1 a deploy that finishes after dev was approved is kept on the stage as deleting, so its teardown shows") func lateDeploy() throws {
        var d = deliverable(nil, decided: .approved)
        var late = link(.building); late.id = Self.otherID
        let kept = d.recordTestLink(late, now: noon)
        #expect(!kept)
        #expect(d.stages[1].testLink == nil)
        #expect(d.stages[1].outgoingTestLinks?.map { $0.id } == [Self.otherID])
        #expect(d.stages[1].outgoingTestLinks?.first?.state == .deleting)
        let failed = d.markTestLinkDeleteFailed(id: Self.otherID, reason: "The reaper could not be started.", now: noon)
        #expect(failed)
        let s = try #require(testLinkScreen(d.stages[1], currentPins: Self.pins, hasEnvironment: true, now: noon))
        #expect(s.previous == [TestLinkScreen.Previous(id: Self.otherID, deleting: false, failure: "The reaper could not be started.")])
        #expect(s.isError)
    }

    @Test("CF-632 F1 approval picks the live link in the same change that records it") func approvalPicksLink() throws {
        var (book, id) = bookAwaitingDev(link(.ready))
        #expect(book.deliverables[0].awaiting?.kind == .dev)
        // As AppModel.approveStage does it, in one change: pick the link, then record the approval.
        let picked = book.deliverables[0].awaiting.flatMap(testLinkToDeleteOnApproval)
        book.approveStage(id, pins: Self.pins, link: nil, now: noon)
        #expect(picked == Self.linkID)
        #expect(book.deliverables[0].stages[1].decided == .approved)
        #expect(book.deliverables[0].stages[1].testLink?.state == .deleting)
    }

    @Test("CF-632 F2 approving dev keeps a link whose delete failed as it is, reason and Try again") func approveKeepsDeleteFailed() throws {
        var (book, id) = bookAwaitingDev(link(.deleteFailed, failure: "Bucket not empty"))
        #expect(book.deliverables[0].awaiting?.kind == .dev)
        // As AppModel.approveStage does it, in one change: pick the link, then record the approval.
        let picked = book.deliverables[0].awaiting.flatMap(testLinkToDeleteOnApproval)
        book.approveStage(id, pins: Self.pins, link: nil, now: noon)
        #expect(picked == nil)
        #expect(book.deliverables[0].stages[1].testLink?.state == .deleteFailed)
        #expect(book.deliverables[0].stages[1].testLink?.failure == "Bucket not empty")
        let s = try #require(testLinkScreen(book.deliverables[0].stages[1], currentPins: Self.pins, hasEnvironment: true, now: noon))
        #expect(s.actions == [.retry])
    }

    @Test("CF-632 F3 a status read begun before Try again is discarded; one after it counts") func retryIgnoresOlderRead() {
        var d = deliverable(link(.deleteFailed, failure: "Bucket not empty"), decided: .approved)
        let started = d.startTestLinkDelete(id: Self.linkID, now: noon)
        #expect(started)
        #expect(d.stages[1].testLink?.state == .deleting)
        let old = d.applyTestLinkStatus(SandboxStatus(id: Self.linkID, state: .deleteFailed, failure: "Bucket not empty"), readAt: ago(1), now: noon)
        #expect(!old)
        #expect(d.stages[1].testLink?.state == .deleting)
        let accepted = d.applyTestLinkStatus(SandboxStatus(id: Self.linkID, state: .deleting), readAt: noon, now: noon)
        _ = accepted
        #expect(d.stages[1].testLink?.state == .deleting)
        let screen = testLinkScreen(d.stages[1], currentPins: Self.pins, hasEnvironment: true, now: noon)
        #expect(screen?.polls == true)
        let done = d.applyTestLinkStatus(SandboxStatus(id: Self.linkID, state: .deleted), readAt: noon.addingTimeInterval(15), now: noon.addingTimeInterval(15))
        #expect(done)
        #expect(d.stages[1].testLink?.state == .deleted)
    }

    @Test("CF-632 F3 a status for a link on its second deploy is applied to that deploy") func statusUsesLinkDeploy() {
        var l = link(.deleting); l.deploy = 2; l.deletingAt = ago(5)
        var d = deliverable(l, decided: .approved)
        let failed = d.markTestLinkDeleteFailed(id: Self.linkID, reason: "Role missing", now: noon)
        #expect(failed)
        #expect(d.stages[1].testLink?.state == .deleteFailed)
        var again = deliverable(l, decided: .approved)
        let deleted = again.markTestLinkDeleted(id: Self.linkID, now: noon)
        #expect(deleted)
        #expect(again.stages[1].testLink?.state == .deleted)
    }

    @Test("CF-632 F4 the vault hears of a link only once it is deleted or its delete failed, not while deleting") func endedLinks() {
        let before = deliverable(link(.ready), decided: .approved)
        var after = before
        after.markTestLinkDeleting(now: noon)
        #expect(testLinksEnded(before: before, after: after).isEmpty)
        var deleted = after
        _ = deleted.markTestLinkDeleted(id: Self.linkID, now: noon)
        #expect(testLinksEnded(before: after, after: deleted).map { $0.id } == [Self.linkID])
        var failed = after
        _ = failed.markTestLinkDeleteFailed(id: Self.linkID, reason: "Bucket not empty", now: noon)
        #expect(testLinksEnded(before: after, after: failed).map { $0.state } == [.deleteFailed])
        #expect(testLinksEnded(before: failed, after: failed).isEmpty)
    }

    @Test("CF-632 F5 a redeploy keeps following the old link until it is gone, and shows its failed delete") func redeployKeepsOld() throws {
        var d = deliverable(link(.ready))
        var fresh = link(.building, pins: ["acme/shop@3333333"]); fresh.id = Self.otherID
        let r = d.recordTestLink(fresh, now: noon)
        #expect(r)
        #expect(d.stages[1].testLink?.id == Self.otherID)
        #expect(d.stages[1].outgoingTestLinks?.map { $0.id } == [Self.linkID])
        #expect(d.stages[1].outgoingTestLinks?.first?.state == .deleting)
        #expect(testLinkScreen(d.stages[1], currentPins: ["acme/shop@3333333"], hasEnvironment: true, now: noon)?.polls == true)
        let moved = d.applyTestLinkStatus(SandboxStatus(id: Self.linkID, state: .deleteFailed, failure: "Bucket not empty"), readAt: noon, now: noon)
        #expect(moved)
        let s = try #require(testLinkScreen(d.stages[1], currentPins: ["acme/shop@3333333"], hasEnvironment: true, now: noon))
        #expect(s.previous == [TestLinkScreen.Previous(id: Self.linkID, deleting: false, failure: "Bucket not empty")])
        // Try again on it deletes that link, not the current one.
        let again = d.startTestLinkDelete(id: Self.linkID, now: noon.addingTimeInterval(1))
        #expect(again)
        #expect(d.stages[1].outgoingTestLinks?.first?.state == .deleting)
        #expect(d.stages[1].testLink?.state == .building)
    }

    @Test("CF-632 F6 Redeploy of an e-mail list link asks for the list again") func redeployAsksEmails() throws {
        var l = link(.ready, readyAfter: 5); l.mode = .emails; l.emailCount = 2
        let s = try #require(screen(dev(l), pins: ["acme/shop@3333333"]))
        #expect(s.actions.contains(.redeploy))
        #expect(s.redeployAsksEmails)
        let plain = try #require(screen(dev(link(.ready, readyAfter: 5)), pins: ["acme/shop@3333333"]))
        #expect(!plain.redeployAsksEmails)
    }

    @Test("CF-632 F7 project names that differ only in case or accents never share a file") func emailFileNames() {
        let support = URL(fileURLWithPath: "/tmp/x")
        let names = ["Shop", "shop", "SHOP", "Café", "café", "a%41", "aA", "../x", "a b", "a_b"]
        let files = names.map { testLinkEmailsFile(support: support, project: $0).lastPathComponent.lowercased() }
        #expect(Set(files).count == names.count)
        #expect(files.allSatisfy { !$0.contains("/") && !$0.hasPrefix(".") })
    }

    @Test("CF-632 F8 cost is asked at most hourly, not while building and not once final") func costDue() {
        #expect(testLinkCostDue(link(.ready), lastAsked: nil, now: noon))
        #expect(!testLinkCostDue(link(.ready), lastAsked: ago(30), now: noon))
        #expect(testLinkCostDue(link(.ready), lastAsked: ago(61), now: noon))
        #expect(!testLinkCostDue(link(.building), lastAsked: nil, now: noon))
        #expect(!testLinkCostDue(link(.ready, cost: .final(2)), lastAsked: nil, now: noon))
        #expect(testLinkCostDue(link(.deleted), lastAsked: nil, now: noon))
    }

    // MARK: verifier round 2

    @Test("CF-632 F5 a redeploy that queues the old link's teardown again shows it deleting, not its stale failure") func redeployRequeuesFailed() throws {
        var d = deliverable(link(.deleteFailed, failure: "Bucket not empty"))
        var fresh = link(.building, pins: ["acme/shop@3333333"]); fresh.id = Self.otherID
        let r = d.recordTestLink(fresh, now: noon)
        #expect(r)
        let old = try #require(d.stages[1].outgoingTestLinks?.first)
        #expect(old.id == Self.linkID && old.state == .deleting && old.deletingAt == noon)
        let s = try #require(testLinkScreen(d.stages[1], currentPins: ["acme/shop@3333333"], hasEnvironment: true, now: noon))
        #expect(s.previous == [TestLinkScreen.Previous(id: Self.linkID, deleting: true, failure: nil)])
        #expect(s.polls && !s.isError)
        // The failure read before the redeploy queued it again is dropped.
        let stale = d.applyTestLinkStatus(SandboxStatus(id: Self.linkID, state: .deleteFailed, failure: "Bucket not empty"), readAt: ago(1), now: noon)
        #expect(!stale)
    }

    @Test("CF-632 F9 a ready link past its expiry offers no Copy, Open or Extend and is read until the account removes it") func expiredReady() throws {
        var l = link(.ready, readyAfter: 5)
        l.expiresAt = ago(1)
        let s = try #require(screen(dev(l)))
        #expect(s.status == .deleting)
        #expect(s.actions.isEmpty)
        #expect(s.polls)
        // The open panel reads the current link once, whatever its state.
        #expect(testLinksToRead(deliverable(link(.ready, readyAfter: 5)), opening: true, now: noon).map { $0.id } == [Self.linkID])
        #expect(testLinksToRead(deliverable(link(.ready, readyAfter: 5)), opening: false, now: noon).isEmpty)
        #expect(testLinksToRead(deliverable(link(.building)), opening: false, now: noon).map { $0.id } == [Self.linkID])
    }

    @Test("CF-632 F4 a cost that arrives after the link ended (first estimate, then final) gets its own vault event") func costAfterEnd() {
        var ended = link(.deleted, readyAfter: 14, cost: .pending)
        let before = deliverable(ended, decided: .approved)
        var after = before
        _ = after.setTestLinkCost(id: Self.linkID, cost: .estimated(2.5))
        #expect(testLinkCostsSettled(before: before, after: after).map { $0.id } == [Self.linkID])
        var revised = after
        _ = revised.setTestLinkCost(id: Self.linkID, cost: .estimated(2.6))
        #expect(testLinkCostsSettled(before: after, after: revised).isEmpty, "a revised estimate is not news")
        var settled = after
        _ = settled.setTestLinkCost(id: Self.linkID, cost: .final(2.75))
        #expect(testLinkCostsSettled(before: after, after: settled).map { $0.id } == [Self.linkID])
        #expect(testLinkCostsSettled(before: settled, after: settled).isEmpty)
        // A live link's final cost waits for its end event.
        let live = deliverable(link(.ready, cost: .estimated(1)))
        var liveFinal = live
        _ = liveFinal.setTestLinkCost(id: Self.linkID, cost: .final(1))
        #expect(testLinkCostsSettled(before: live, after: liveFinal).isEmpty)
        ended.cost = .final(2.75)
        let e = testLinkCostEvent(settled, link: ended, at: noon)
        #expect(e.id == "testlink/d1/\(Self.linkID)/cost/final")
        #expect("\(e.changes)".contains("Cost: US$ 2.75"))
        #expect(!"\(e.changes)".contains("@"))
        // Ended links keep being asked for their cost until it is final.
        #expect(testLinkCostDue(ended, lastAsked: nil, now: noon) == false)
        #expect(testLinkCostDue(link(.deleted, cost: .estimated(1)), lastAsked: ago(61), now: noon))
    }

    // MARK: round 3

    @Test("CF-632 F9 an opening read asked while another read runs is kept and runs when that one ends") func openingReadQueued() {
        var reads = TestLinkReads()
        let first = reads.begin("d1", opening: false)
        let opening = reads.begin("d1", opening: true)
        let tick = reads.begin("d1", opening: false)
        let owed = reads.end("d1")
        let owedRun = reads.begin("d1", opening: true)
        let nothingOwed = reads.end("d1")
        #expect(first && !opening && !tick)
        #expect(owed)
        #expect(owedRun && !nothingOwed)
        // The owed read reads the current ready link, not only the links that build or are being deleted.
        var d = deliverable(link(.ready, readyAfter: 5))
        var old = link(.deleting); old.id = Self.otherID
        d.stages[1].outgoingTestLinks = [old]
        #expect(testLinksToRead(d, opening: true, now: noon).map { $0.id } == [Self.linkID, Self.otherID])
    }

    @Test("CF-632 F11 a replaced link whose cost is not final is kept, hidden, until final or 3 days after it ended") func replacedKeepsCost() throws {
        var gone = link(.deleted, cost: .pending); gone.deletingAt = noon
        var d = deliverable(gone)
        var fresh = link(.building, pins: ["acme/shop@3333333"]); fresh.id = Self.otherID
        let r = d.recordTestLink(fresh, now: noon.addingTimeInterval(60))
        #expect(r)
        #expect(d.stages[1].outgoingTestLinks?.map { $0.id } == [Self.linkID])
        let s = try #require(testLinkScreen(d.stages[1], currentPins: ["acme/shop@3333333"], hasEnvironment: true, now: noon))
        #expect(s.previous.isEmpty)
        let costed = d.setTestLinkCost(id: Self.linkID, cost: .estimated(1.5))
        #expect(costed)
        // A final cost lets it go at the next record.
        var settled = d
        _ = settled.setTestLinkCost(id: Self.linkID, cost: .final(1.6))
        var newer = link(.building); newer.id = "bbbbbbbbbbbbbbbbbbbbbbbbbb"
        _ = settled.recordTestLink(newer, now: noon.addingTimeInterval(120))
        #expect(!(settled.stages[1].outgoingTestLinks ?? []).contains { $0.id == Self.linkID })
        // So does the end of the 3 days.
        var late = d
        _ = late.recordTestLink(newer, now: noon.addingTimeInterval(72 * 3600 + 1))
        #expect(!(late.stages[1].outgoingTestLinks ?? []).contains { $0.id == Self.linkID })
        var early = d
        _ = early.recordTestLink(newer, now: noon.addingTimeInterval(71 * 3600))
        #expect((early.stages[1].outgoingTestLinks ?? []).contains { $0.id == Self.linkID })
    }

    @Test("CF-632 F11 a deleted outgoing link with a pending cost is kept too") func outgoingDeletedKeepsCost() {
        var old = link(.deleted, cost: .pending); old.id = Self.otherID; old.deletingAt = noon
        var d = deliverable(link(.ready))
        d.stages[1].outgoingTestLinks = [old]
        var fresh = link(.building); fresh.id = "bbbbbbbbbbbbbbbbbbbbbbbbbb"
        _ = d.recordTestLink(fresh, now: noon.addingTimeInterval(60))
        #expect(d.stages[1].outgoingTestLinks?.map { $0.id } == [Self.otherID, Self.linkID])
        let costed = d.setTestLinkCost(id: Self.otherID, cost: .final(2))
        #expect(costed)
    }

    // MARK: round 4

    @Test("CF-632 F11 the 3 days count from when the link reached deleted, kept on the record, for retention and cost follow-up") func deletedAtCounts() throws {
        var l = link(.deleting, cost: .pending)
        l.deletingAt = ago(80 * 60)
        var d = deliverable(l, decided: .approved)
        let moved = d.applyTestLinkStatus(SandboxStatus(id: Self.linkID, state: .deleted), readAt: noon, now: noon)
        #expect(moved)
        let deleted = try #require(d.stages[1].testLink)
        #expect(deleted.state == .deleted && deleted.deletedAt == noon)
        #expect(testLinkCostFollowUntil(deleted) == noon.addingTimeInterval(72 * 3600))
        // Saved and read back, the time is still there.
        let decoded = try JSONDecoder().decode(TestLink.self, from: JSONEncoder().encode(deleted))
        #expect(decoded.deletedAt == noon)
        // Replaced a minute later, its pending cost record stays (hidden) for the 3 days from deleted.
        var open = deliverable(deleted)
        var fresh = link(.building); fresh.id = Self.otherID
        _ = open.recordTestLink(fresh, now: noon.addingTimeInterval(60))
        #expect(open.stages[1].outgoingTestLinks?.map { $0.id } == [Self.linkID])
        var later = open
        var newer = link(.building); newer.id = "bbbbbbbbbbbbbbbbbbbbbbbbbb"
        _ = later.recordTestLink(newer, now: noon.addingTimeInterval(72 * 3600 + 1))
        #expect(!(later.stages[1].outgoingTestLinks ?? []).contains { $0.id == Self.linkID })
        // The other ways a link reaches deleted keep the time too.
        var marked = deliverable(link(.deleting), decided: .approved)
        _ = marked.markTestLinkDeleted(id: Self.linkID, now: noon)
        #expect(marked.stages[1].testLink?.deletedAt == noon)
    }

    // MARK: round 6

    @Test("CF-632 F1 dev approved while a deploy runs: the late link's delete fails and the approved dev stage shows the reason and Try again")
    func lateDeployDeleteFailsAfterApproval() throws {
        // The deploy is still running: no link on the dev stage yet when he approves.
        var (book, id) = bookAwaitingDev(link(.ready))
        book.change(id) { $0.stages[1].testLink = nil }
        #expect(book.deliverables[0].awaiting?.kind == .dev)
        // As AppModel.approveStage does it, in one change: pick the link (none yet), then record the approval.
        let picked = book.deliverables[0].awaiting.flatMap(testLinkToDeleteOnApproval)
        book.approveStage(id, pins: Self.pins, link: nil, now: noon)
        #expect(picked == nil)
        #expect(book.deliverables[0].stages[1].decided == .approved)
        // The deploy finishes: recordDeployed keeps it on the stage as deleting and hands it to tearDownTestLink.
        var late = link(.building); late.id = Self.otherID
        var kept = true
        book.change(id) { kept = $0.recordTestLink(late, now: noon.addingTimeInterval(60)) }
        #expect(!kept)
        // runTestLinkDelete: the account refuses the delete.
        var failed = false
        book.change(id) { failed = $0.markTestLinkDeleteFailed(id: Self.otherID, reason: "The reaper could not be started.", now: noon.addingTimeInterval(61)) }
        #expect(failed)
        let stage = book.deliverables[0].stages[1]
        #expect(stage.decided == .approved)
        let s = try #require(testLinkScreen(stage, currentPins: Self.pins, hasEnvironment: true, now: noon.addingTimeInterval(62)))
        // The panel draws each previous link that is not deleting with its reason and a Try again button.
        #expect(s.previous == [TestLinkScreen.Previous(id: Self.otherID, deleting: false, failure: "The reaper could not be started.")])
        #expect(s.isError)
        // Try again (deleteTestLink with that link's id) starts the delete again.
        var again = false
        book.change(id) { again = $0.startTestLinkDelete(id: Self.otherID, now: noon.addingTimeInterval(120)) }
        #expect(again)
        #expect(book.deliverables[0].stages[1].outgoingTestLinks?.first?.state == .deleting)
    }
}

