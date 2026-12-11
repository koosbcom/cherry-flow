import Foundation
import Testing
@testable import CherryCore

// Step 8, Part B (R140–R141): the journal of vault events, kept in Application Support so nothing is lost on a crash or a failed write.

private func event(_ id: String, project: String = "Storefront", at: Date = noon) -> VaultEvent {
    VaultEvent(id: id, project: project, message: "\(id): test", changes: [.log(line: "- \(id) %%\(id)%%", id: id)], at: at)
}

@Suite struct VaultJournalTests {
    @Test("R140 an event id already applied or already waiting is not added again") func idempotent() {
        var j = VaultJournal()
        let first = j.add(event("CF-1/done")), second = j.add(event("CF-1/done"))
        #expect(first && !second)
        j.done("CF-1/done")
        let after = j.add(event("CF-1/done"))
        #expect(!after)
        #expect(j.pendingCount(project: "Storefront") == 0)
    }

    @Test("R141 a project's events wait until it has been quiet for 2 s, then come out in order") func debounce() {
        var j = VaultJournal()
        j.add(event("a", at: noon)); j.add(event("b", at: noon.addingTimeInterval(1.5))); j.add(event("c", project: "Deals", at: noon))
        #expect(j.ready(now: noon.addingTimeInterval(2.5)).map(\.id) == ["c"])
        #expect(j.ready(now: noon.addingTimeInterval(3.6)).map(\.id) == ["a", "b", "c"])
    }

    @Test("R141 a failed event backs off from 2 s, doubling, up to 5 minutes, and blocks the events after it in its project") func backoff() {
        #expect((0..<10).map { VaultJournal.backoff(attempt: $0) } == [2, 4, 8, 16, 32, 64, 128, 256, 300, 300])
        var j = VaultJournal()
        j.add(event("a")); j.add(event("b"))
        let t = noon.addingTimeInterval(3)
        j.failed("a", now: t, jitter: 0)
        #expect(j.ready(now: t.addingTimeInterval(1)).isEmpty)
        #expect(j.ready(now: t.addingTimeInterval(2)).map(\.id) == ["a", "b"])
        j.failed("a", now: t, jitter: 0.5)
        #expect(j.ready(now: t.addingTimeInterval(4.9)).isEmpty)
        #expect(j.ready(now: t.addingTimeInterval(6)).map(\.id) == ["a", "b"])
        #expect(j.pendingCount(project: "Storefront") == 2)
    }

    @Test("R140 the journal survives a restart, and keeps at most 5,000 applied ids") func codable() throws {
        var j = VaultJournal()
        for i in 0..<5_010 { j.add(event("x\(i)")); j.done("x\(i)") }
        j.add(event("waiting"))
        let back = try JSONDecoder().decode(VaultJournal.self, from: JSONEncoder().encode(j))
        #expect(back == j)
        #expect(back.applied.count == 5_000 && back.applied.first == "x10")
        #expect(back.pendingCount(project: "Storefront") == 1)
    }
}
