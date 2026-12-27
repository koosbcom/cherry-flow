import Foundation
import Testing
@testable import CherryCore

// CF-622: the dev stage keeps its test link (id, URL, access, pins, state, expiry, time to ready and cost). No network here.

private let day: Double = 24 * 60
private let devSettings = ProjectSettings(stages: [.local, .dev, .prod], devName: "staging", devURL: "https://staging.example.com", prodName: "production", prodURL: "https://example.com")

private func staged() -> Deliverable {
    let draft = DeliverableDraft(feature: "Saved cart", name: "Saved cart", promise: "People find their cart again.", stages: defaultStageChoices(devSettings))
    return Deliverable(draft: draft, project: "Storefront", rollout: nil, estimate: nil, at: noon,
                       stageCards: [.local: "CF-10", .dev: "CF-12", .prod: "CF-13"], settings: devSettings)
}
private func board(_ stages: [String: CardStage]) -> [FeatureCard] {
    stages.sorted { $0.key < $1.key }.map { id, stage in
        FeatureCard(id: id, project: "Storefront", feature: "Saved cart", seen: SeenCard(title: id, shortLink: id, stage: stage, started: stage != .resting))
    }
}
private func link(createdAt: Date = noon, state: TestLinkState = .building, pins: [String] = ["acme/storefront@abc1234"]) -> TestLink {
    var l = TestLink(id: "abcdefghijklmnopqrstuvwxyz", url: "https://abcdefghijklmnopqrstuvwxyz.test.example.com", mode: .link,
                     pins: pins, createdAt: createdAt)
    l.state = state
    return l
}
private func isDNSLabel(_ s: String) -> Bool { s.wholeMatch(of: /[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/) != nil }

@Suite struct TestLinkTests {
    @Test("CF-622 ids are 26 lowercase base32 characters, valid DNS labels, all different in 1,000 calls") func ids() {
        let ids = (0..<1000).map { _ in newTestLinkID() }
        #expect(Set(ids).count == 1000)
        for id in ids {
            #expect(id.count == 26)
            #expect(id.allSatisfy { "abcdefghijklmnopqrstuvwxyz234567".contains($0) })
            #expect(isDNSLabel(id))
        }
    }

    @Test("CF-622 the URL is the id as a subdomain of his domain") func url() {
        #expect(testLinkURL(id: "abc234", domain: "test.example.com") == "https://abc234.test.example.com")
        #expect(testLinkURL(id: "abc234", domain: " .Test.Example.com. ") == "https://abc234.test.example.com")
    }

    @Test("CF-622 a new link builds, costs pending, expires in 48 h and never past creation + 7 d") func newLink() {
        let l = link()
        #expect(l.state == .building && l.cost == .pending && l.readyAt == nil && l.failure == nil)
        #expect(l.expiresAt == noon.addingTimeInterval(48 * 3600))
        #expect(l.maxExpiresAt == noon.addingTimeInterval(7 * 24 * 3600))
        #expect(TestLinkExpiry.default == .h48)
        let lengths: [TimeInterval] = [3600, 24 * 3600, 48 * 3600, 7 * 24 * 3600]
        #expect(TestLinkExpiry.allCases.map(\.seconds) == lengths)
        let short = TestLink(id: "a", url: "u", mode: .emails, emailCount: 2, pins: [], createdAt: noon, expiry: .h1)
        #expect(short.expiresAt == noon.addingTimeInterval(3600) && short.emailCount == 2 && short.mode == .emails)
    }

    @Test("CF-622 extending 7 d a link made 6 d ago stops at maxExpiresAt") func extendCaps() {
        var l = link(createdAt: ago(6 * day), state: .ready)
        let moved1 = l.extend(by: .d7, now: noon)
        #expect(moved1)
        #expect(l.expiresAt == l.createdAt.addingTimeInterval(7 * 24 * 3600))
        #expect(l.expiresAt == l.maxExpiresAt)
        let moved101 = l.extend(by: .h1, now: noon)
        #expect(!moved101, "already at the cap: nothing moves")
    }

    @Test("CF-622 extending adds to the later of expiry and now, and never shortens") func extendFromNow() {
        var l = link(createdAt: ago(3 * day), state: .ready) // expired a day ago
        let moved2 = l.extend(by: .h1, now: noon)
        #expect(moved2)
        #expect(l.expiresAt == noon.addingTimeInterval(3600))
        var fresh = link(state: .ready)
        let moved3 = fresh.extend(by: .h24, now: noon)
        #expect(moved3)
        #expect(fresh.expiresAt == noon.addingTimeInterval(72 * 3600))
    }

    @Test("CF-622 a link being deleted, deleted or failed to delete is not extended") func extendRefused() {
        for state in [TestLinkState.deleting, .deleted, .deleteFailed] {
            var l = link(state: state)
            let before = l.expiresAt
            let moved4 = l.extend(by: .h24, now: noon)
            #expect(!moved4)
            #expect(l.expiresAt == before)
        }
    }

    @Test("CF-622 changed pins make the link stale; the same pins in another order do not") func stale() {
        let l = link(pins: ["acme/storefront@abc1234", "acme/api@def5678"])
        #expect(!l.isStale(currentPins: ["acme/api@def5678", "acme/storefront@abc1234"]))
        #expect(l.isStale(currentPins: ["acme/api@0000000", "acme/storefront@abc1234"]))
        #expect(l.isStale(currentPins: ["acme/storefront@abc1234"]))
        #expect(l.isStale(currentPins: ["acme/storefront@abc1234", "acme/api@def5678", "acme/web@1111111"]))
    }

    @Test("CF-622 e-mails are hashed lowercase, trimmed, once each; text that is no e-mail is dropped") func hashes() {
        #expect(emailHashes([" Ana@Exemplo.com "]) == emailHashes(["ana@exemplo.com"]))
        #expect(emailHashes(["ana@exemplo.com"]) == [judgeSHA256Hex("ana@exemplo.com")])
        #expect(emailHashes(["ana@exemplo.com", "ANA@exemplo.com", "bia@exemplo.com"]).count == 2)
        #expect(emailHashes(["not an e-mail", "", "ana@", "@exemplo.com", "a b@exemplo.com", "ana@exemplo"]) == [])
        #expect(!emailHashes(["ana@exemplo.com"]).contains { $0.contains("@") })
    }

    @Test("CF-622 25 min to ready and US$ 12 become notes and never fail the stage") func targets() {
        var book = DeliverableBook(); _ = book.save(staged(), board: [], dispatcher: DispatcherData())
        _ = book.look(board(["CF-10": .done, "CF-12": .needsYou, "CF-13": .resting]), dispatcher: DispatcherData())
        var l = link(createdAt: ago(25), state: .ready)
        l.readyAt = noon; l.cost = .final(12)
        book.change(book.deliverables[0].id) { d in d.stages[1].testLink = l }
        let d = book.deliverables[0]
        let before = d.passed(d.stages[1])
        let notes = TestLinkTargets.standard.notes(for: l)
        #expect(notes == [.slowToReady(minutes: 25, target: 20), .overCost(usd: 12, target: 10)])
        #expect(notes.allSatisfy { !$0.text.isEmpty })
        #expect(d.passed(d.stages[1]) == before && d.stages[1].decided == nil && d.status == .ready)
        var quick = link(createdAt: ago(5), state: .ready)
        quick.readyAt = noon; quick.cost = .estimated(3)
        #expect(TestLinkTargets.standard.notes(for: quick) == [])
        #expect(TestLinkTargets.standard.notes(for: link()) == [], "no time or cost yet: no note")
    }

    @Test("CF-622 approving the dev stage with a ready link moves the link to deleting") func approveDeletes() {
        var book = DeliverableBook(); _ = book.save(staged(), board: [], dispatcher: DispatcherData())
        let id = book.deliverables[0].id
        _ = book.look(board(["CF-10": .done, "CF-12": .needsYou, "CF-13": .resting]), dispatcher: DispatcherData())
        book.change(id) { d in
            let moved5 = d.startTestLink(id: "abc234", url: "https://abc234.test.example.com", mode: .link, emailCount: 0, pins: ["acme/storefront@abc1234"], now: ago(30))
            #expect(moved5)
            let moved6 = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready)], now: ago(10))
            #expect(moved6)
        }
        #expect(book.deliverables[0].stages[1].testLink?.state == .ready)
        #expect(book.deliverables[0].awaiting?.kind == .dev)
        book.approveStage(id, pins: ["acme/storefront@abc1234"], link: nil, now: noon)
        #expect(book.deliverables[0].stages[1].decided == .approved)
        #expect(book.deliverables[0].stages[1].testLink?.state == .deleting)
    }

    @Test("CF-622 approving another stage leaves the dev link alone") func approveLocalKeeps() {
        var book = DeliverableBook(); _ = book.save(staged(), board: [], dispatcher: DispatcherData())
        let id = book.deliverables[0].id
        book.change(id) { d in _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: noon) }
        _ = book.look(board(["CF-10": .needsYou, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
        book.approveStage(id, pins: [], link: nil, now: noon)
        #expect(book.deliverables[0].stages[1].testLink?.state == .building)
    }

    @Test("CF-622 a deliverable saved before the test link decodes with none") func oldDeliverable() throws {
        let d = staged()
        var raw = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) as? [String: Any])
        var stages = try #require(raw["stages"] as? [[String: Any]])
        for i in stages.indices { stages[i]["testLink"] = nil }
        raw["stages"] = stages
        let back = try JSONDecoder().decode(Deliverable.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(back.stages.count == 3 && back.stages.allSatisfy { $0.testLink == nil })
    }

    @Test("CF-622 a link round-trips through JSON, cost included") func roundTrip() throws {
        for cost in [TestLinkCost.pending, .estimated(1.25), .final(12)] {
            var l = link(state: .failed); l.cost = cost; l.failure = "Stack rolled back"; l.readyAt = noon
            var d = staged(); d.stages[1].testLink = l
            let back = try JSONDecoder().decode(Deliverable.self, from: JSONEncoder().encode(d))
            #expect(back.stages[1].testLink == l)
        }
    }

    @Test("CF-622 start puts a building link on the dev stage, and refuses without one or while one is busy") func start() {
        var d = staged()
        let moved7 = d.startTestLink(id: "abc234", url: "u", mode: .emails, emailCount: 3, pins: ["acme/storefront@abc1234"], now: noon, expiry: .h1)
        #expect(moved7)
        let l = d.stages[1].testLink
        #expect(l?.state == .building && l?.emailCount == 3 && l?.mode == .emails && l?.expiresAt == noon.addingTimeInterval(3600))
        let moved102 = d.startTestLink(id: "xyz234", url: "u2", mode: .link, emailCount: 0, pins: [], now: noon)
        #expect(!moved102, "already building")
        #expect(d.stages[1].testLink?.id == "abc234")
        let moved8 = d.markTestLinkDeleting(now: noon)
        #expect(moved8)
        let moved103 = d.startTestLink(id: "xyz234", url: "u2", mode: .link, emailCount: 0, pins: [], now: noon)
        #expect(!moved103, "still deleting")
        var noDev = Deliverable(project: "Storefront", feature: "Saved cart", name: "Saved cart")
        let moved9 = noDev.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: noon)
        #expect(!moved9)
    }

    @Test("CF-622 a ready link may be redeployed under its id, never replaced by another id") func redeploy() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: ["acme/storefront@abc1234"], now: ago(60))
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready, cost: .estimated(2))], now: ago(50))
        let moved104 = d.startTestLink(id: "xyz234", url: "u2", mode: .link, emailCount: 0, pins: [], now: noon)
        #expect(!moved104, "the old one would be left running")
        let moved10 = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: ["acme/storefront@fff9999"], now: noon)
        #expect(moved10)
        let l = d.stages[1].testLink
        #expect(l?.state == .building && l?.pins == ["acme/storefront@fff9999"] && l?.readyAt == nil && l?.cost == .pending && l?.deployedAt == noon && l?.deploy == 2)
        _ = d.markTestLinkDeleting(now: noon)
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", deploy: 2, state: .deleted)], now: noon)
        #expect(d.stages[1].testLink?.state == .deleted)
        let moved105 = d.startTestLink(id: "xyz234", url: "u2", mode: .link, emailCount: 0, pins: [], now: noon)
        #expect(moved105, "gone: a new id is fine")
    }

    @Test("CF-622 the sandbox list moves the link: ready once, failed with its reason, costs only go forward") func update() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(25))
        let moved11 = d.updateTestLink(from: [SandboxStatus(id: "other", state: .ready)], now: ago(20))
        #expect(!moved11, "another link's status")
        #expect(d.stages[1].testLink?.state == .building)
        let moved12 = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready, cost: .estimated(4))], now: noon)
        #expect(moved12)
        #expect(d.stages[1].testLink?.readyAt == noon && d.stages[1].testLink?.cost == .estimated(4))
        let moved13 = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready, cost: .estimated(4))], now: noon.addingTimeInterval(60))
        #expect(!moved13, "twice: no change")
        #expect(d.stages[1].testLink?.readyAt == noon)
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready, cost: .final(5))], now: noon)
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready, cost: .pending)], now: noon)
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready, cost: .estimated(9))], now: noon)
        #expect(d.stages[1].testLink?.cost == .final(5))
        let moved14 = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .failed, failure: "Stack rolled back")], now: noon)
        #expect(moved14)
        #expect(d.stages[1].testLink?.state == .failed && d.stages[1].testLink?.failure == "Stack rolled back")
    }

    @Test("CF-622 a link being deleted never comes back from an older status, and ends deleted or deleteFailed") func deleting() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(25))
        let moved15 = d.markTestLinkDeleting(now: ago(5))
        #expect(moved15)
        let moved106 = d.markTestLinkDeleting(now: ago(5))
        #expect(!moved106, "twice: no change")
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready)], now: noon) // only notes that the list shows it
        #expect(d.stages[1].testLink?.state == .deleting)
        let moved16 = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready)], now: noon)
        #expect(!moved16, "the same stale status twice: no change")
        let moved17 = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .deleteFailed, failure: "Bucket not empty")], now: noon)
        #expect(moved17)
        #expect(d.stages[1].testLink?.state == .deleteFailed && d.stages[1].testLink?.failure == "Bucket not empty")
        let moved107 = d.markTestLinkDeleting(now: noon.addingTimeInterval(60))
        #expect(moved107, "a failed delete may be tried again")
        let moved108 = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: noon.addingTimeInterval(120)), now: noon.addingTimeInterval(120))
        #expect(moved108, "gone from the list while deleting: deleted")
        #expect(d.stages[1].testLink?.state == .deleted)
        let moved18 = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready)], now: noon)
        #expect(!moved18)
        let moved19 = d.markTestLinkDeleting(now: noon)
        #expect(!moved19)
    }

    @Test("CF-622 a live link missing from the list counts as deleted only once it expired") func expiredOffList() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: noon, expiry: .h1)
        let moved20 = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: noon.addingTimeInterval(1800)), now: noon.addingTimeInterval(1800))
        #expect(!moved20)
        #expect(d.stages[1].testLink?.state == .building)
        let moved21 = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: noon.addingTimeInterval(3600)), now: noon.addingTimeInterval(3600))
        #expect(moved21)
        #expect(d.stages[1].testLink?.state == .deleted)
    }

    @Test("CF-622 a fix that restarts the stages keeps the dev link, so it shows stale instead of being forgotten") func restartKeeps() {
        var book = DeliverableBook(); _ = book.save(staged(), board: [], dispatcher: DispatcherData())
        let id = book.deliverables[0].id
        book.change(id) { d in _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: ["acme/storefront@abc1234"], now: noon) }
        book.restartStages(id, cards: [.local: "CF-20", .dev: "CF-22", .prod: "CF-23"])
        #expect(book.deliverables[0].stages[1].testLink?.id == "abc234")
        #expect(book.deliverables[0].stages[1].card == "CF-22")
    }

    // Verifier round 1 (F1–F7).

    @Test("CF-622 F1 malformed addresses are dropped before hashing") func malformedEmails() {
        let bad = ["a..b@example.com", "a@bad/domain.com", ".a@example.com", "a.@example.com", "a@-bad.com", "a@bad-.com",
                   "a@example..com", "a@example.c", "a@exa_mple.com", "a\"b@example.com", "a@[127.0.0.1]"]
        for e in bad { #expect(emailHashes([e]) == [], "\(e)") }
        #expect(emailHashes(["ana.maria+teste@exemplo.com.br", "a_b@sub-domain.example.com"]).count == 2)
    }

    @Test("CF-622 F2 a redeploy under the same id keeps the 7-day cap of the first deploy") func redeployKeepsCap() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(6 * day))
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready)], now: ago(6 * day - 20))
        let cap = ago(6 * day).addingTimeInterval(7 * 24 * 3600)
        let redeployed = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: ["acme/storefront@fff9999"], now: noon, expiry: .d7)
        #expect(redeployed)
        #expect(d.stages[1].testLink?.maxExpiresAt == cap && d.stages[1].testLink?.expiresAt == cap)
        #expect(d.stages[1].testLink?.createdAt == ago(6 * day))
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", deploy: 2, state: .ready)], now: noon)
        let late = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: cap)
        #expect(!late, "past the cap the same link is not brought back")
    }

    @Test("CF-622 F3 a status from the previous deploy does not touch the redeploy") func oldDeployStatus() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: ["acme/storefront@abc1234"], now: ago(60))
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready, readyAt: ago(50), cost: .estimated(2))], now: ago(50))
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: ["acme/storefront@fff9999"], now: ago(10))
        let stale = d.updateTestLink(from: [SandboxStatus(id: "abc234", deploy: 1, state: .ready, readyAt: ago(50), cost: .final(3))], now: noon)
        #expect(!stale)
        let l = d.stages[1].testLink
        #expect(l?.state == .building && l?.readyAt == nil && l?.cost == .pending)
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", deploy: 2, state: .ready, readyAt: ago(50))], now: noon)
        #expect(d.stages[1].testLink?.readyAt == noon, "a ready time before this deploy started is not believed")
        #expect((d.stages[1].testLink?.timeToReady ?? -1) >= 0)
    }

    @Test("CF-622 F4 one empty poll does not delete a link that was never listed; an explicit result still counts") func emptyPoll() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(5))
        _ = d.markTestLinkDeleting(now: ago(4))
        let partial = d.updateTestLink(from: [], now: noon)
        let complete = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: noon), now: noon)
        #expect(!partial && !complete)
        #expect(d.stages[1].testLink?.state == .deleting)
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .deleteFailed, failure: "Role missing")], now: noon)
        #expect(d.stages[1].testLink?.state == .deleteFailed)

        var e = staged()
        _ = e.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(25))
        _ = e.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready)], now: ago(20))
        _ = e.markTestLinkDeleting(now: ago(15))
        _ = e.updateTestLink(from: [], now: noon)
        #expect(e.stages[1].testLink?.state == .deleting, "a list that may be partial proves nothing")
        _ = e.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: noon), now: noon)
        #expect(e.stages[1].testLink?.state == .deleted)
        _ = e.updateTestLink(from: [SandboxStatus(id: "abc234", state: .deleteFailed, failure: "Bucket not empty")], now: noon)
        #expect(e.stages[1].testLink?.state == .deleteFailed, "an explicit result overrides a deletion only inferred")
    }

    @Test("CF-622 F5 an old build failure does not overwrite the cleanup error") func cleanupError() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(25))
        _ = d.markTestLinkDeleting(now: ago(20))
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .deleteFailed, failure: "Bucket not empty")], now: noon)
        let moved = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .failed, failure: "Stack rolled back")], now: noon)
        #expect(!moved)
        #expect(d.stages[1].testLink?.state == .deleteFailed && d.stages[1].testLink?.failure == "Bucket not empty")
    }

    @Test("CF-622 F6 a known ready time is kept even when the first status seen is already deleting") func readyAtWhileDeleting() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(30))
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .deleting, readyAt: ago(5))], now: noon)
        #expect(d.stages[1].testLink?.state == .deleting && d.stages[1].testLink?.readyAt == ago(5))
        let notes = d.stages[1].testLink.map { TestLinkTargets.standard.notes(for: $0) }
        #expect(notes == [.slowToReady(minutes: 25, target: 20)])
    }

    @Test("CF-622 F7 final billing that arrives after deletion is kept, and the link stays deleted") func costAfterDeletion() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(60))
        _ = d.markTestLinkDeleting(now: ago(40))
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .deleted, cost: .estimated(4))], now: ago(30))
        let moved = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .deleted, cost: .final(7))], now: noon)
        #expect(moved)
        #expect(d.stages[1].testLink?.state == .deleted && d.stages[1].testLink?.cost == .final(7))
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .ready)], now: noon)
        #expect(d.stages[1].testLink?.state == .deleted)
    }

    // Verifier round 2 (F1, F4, F8).

    @Test("CF-622 F8 a slash is fine before the @ and still refused in the domain") func slashInLocalPart() {
        #expect(emailHashes(["sales/support@example.com"]) == [judgeSHA256Hex("sales/support@example.com")])
        #expect(emailHashes(["a@bad/domain.com", "a..b@example.com", "a@example/.com"]) == [])
    }

    @Test("CF-622 F4 an empty list read before the link was last listed, or before deleting began, proves nothing") func staleEmptyList() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(30))
        _ = d.updateTestLink(from: SandboxList(statuses: [SandboxStatus(id: "abc234", state: .ready)], complete: true, readAt: ago(20)), now: ago(20))
        _ = d.markTestLinkDeleting(now: ago(10))
        let beforeDeploy = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: ago(40)), now: noon)
        #expect(!beforeDeploy, "read before the deploy, arriving late")
        let beforeDeleting = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: ago(15)), now: noon)
        #expect(!beforeDeleting, "read after it was listed but before deleting began")
        #expect(d.stages[1].testLink?.state == .deleting)
        let replaced = d.startTestLink(id: "xyz234", url: "u2", mode: .link, emailCount: 0, pins: [], now: noon)
        #expect(!replaced, "the original link is not yet known to be gone")
        _ = d.updateTestLink(from: [SandboxStatus(id: "abc234", state: .deleteFailed, failure: "Bucket not empty")], now: ago(3))
        #expect(d.stages[1].testLink?.state == .deleteFailed && d.stages[1].testLink?.failure == "Bucket not empty")
        _ = d.markTestLinkDeleting(now: ago(2))
        let fresh = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: ago(1)), now: noon)
        #expect(fresh && d.stages[1].testLink?.state == .deleted, "a read begun after deleting and after the last listing")
    }

    @Test("CF-622 F4 an empty list read before the link expired does not delete it, even if it arrives after") func staleListBeforeExpiry() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(120), expiry: .h1)
        _ = d.updateTestLink(from: SandboxList(statuses: [SandboxStatus(id: "abc234", state: .ready)], complete: true, readAt: ago(100)), now: ago(100))
        let early = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: ago(90)), now: noon)
        #expect(!early && d.stages[1].testLink?.state == .ready)
        let late = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: ago(30)), now: noon)
        #expect(late && d.stages[1].testLink?.state == .deleted)
    }

    // Verifier round 3 (F9).

    @Test("CF-622 F9 a deleting status from the sandbox sets deletingAt, so a newer empty list then proves the deletion") func deletingFromStatus() {
        var d = staged()
        _ = d.startTestLink(id: "abc234", url: "u", mode: .link, emailCount: 0, pins: [], now: ago(30))
        let t = ago(10)
        _ = d.updateTestLink(from: SandboxList(statuses: [SandboxStatus(id: "abc234", state: .deleting)], complete: true, readAt: t), now: t)
        #expect(d.stages[1].testLink?.state == .deleting && d.stages[1].testLink?.deletingAt == t)
        let gone = d.updateTestLink(from: SandboxList(statuses: [], complete: true, readAt: t.addingTimeInterval(60)), now: t.addingTimeInterval(60))
        #expect(gone && d.stages[1].testLink?.state == .deleted)
    }
}
