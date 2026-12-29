import CherryCore
import Foundation

// CF-632: the dev stage's test link in the app. TestLinkScreen (CherryCore) decides what the panel shows and how each
// answer changes the record; this file runs the cloud calls of TestLinkCloud (CF-631) off the main thread and writes what
// they return into the book. E-mail addresses are kept only in test-link-emails/<project>.json on this Mac: never in the
// book, a card, the vault or a log.

struct TestLinkState {
    /// The cloud call he started, per deliverable.
    var work: [String: TestLinkWork] = [:]
    /// The sentence of the last deploy or redeploy that failed, per deliverable.
    var errors: [String: String] = [:]
    /// Status reads on their way per deliverable, so two never overlap, and opening reads owed until they can run.
    var reads = TestLinkReads()
    /// Links whose delete call is on its way: no status read is taken for them until it answers.
    var deleting: Set<String> = []
    /// Links whose cost is being asked, and when Cost Explorer (billed per request) was last asked, by link id.
    var costReading: Set<String> = []
    var costAt: [String: Date] = [:]
}

extension AppModel {
    func devStage(_ d: Deliverable) -> Stage? { d.stages.first { $0.kind == .dev && $0.decided != .skipped } }

    /// The commits pinned now on the dev stage's card.
    func testLinkPins(_ d: Deliverable) -> [String] {
        guard let card = devStage(d)?.card else { return [] }
        return pinsIn(stageNote(card))
    }

    var hasTestLinkEnvironment: Bool { testLinkEnvironmentExists(support: AppModel.support) }

    func testLinkScreen(for d: Deliverable, now: Date) -> TestLinkScreen? {
        guard !sample else { return nil }
        return CherryCore.testLinkScreen(devStage(d), currentPins: testLinkPins(d), hasEnvironment: hasTestLinkEnvironment,
                                         now: now, work: testLink.work[d.id], error: testLink.errors[d.id])
    }

    /// The list the sheet starts with for this project.
    func savedTestLinkEmails(_ project: String) -> [String] { loadTestLinkEmails(support: AppModel.support, project: project) }

    // MARK: Actions

    func deployTestLink(_ id: String, mode: TestLinkMode, emails: [String], expiry: TestLinkExpiry) {
        guard testLink.work[id] == nil, canEditDeliverables, let d = book.deliverables.first(where: { $0.id == id }) else { return }
        let pins = testLinkPins(d), list = mode == .emails ? normalizedTestLinkEmails(emails) : []
        guard !pins.isEmpty else { return }
        if mode == .emails, list.isEmpty {
            testLink.errors[id] = String(localized: "Add at least one e-mail address.", table: "TestLink", bundle: .cherry)
            return
        }
        let support = AppModel.support, project = d.project
        testLink.work[id] = TestLinkWork(kind: .deploy, since: Date()); testLink.errors[id] = nil
        Task {
            let result = await testLinkCall(support) { try $0.deploy(pins: pins, project: project, deliverable: id, expiry: expiry, mode: mode, emails: list, now: Date()) }
            testLink.work[id] = nil
            switch result {
            case .success(let link):
                if mode == .emails { saveEmails(list, project: project) }
                recordDeployed(id, link: link)
            case .failure(let error):
                testLink.errors[id] = testLinkSentence(error)
            }
        }
    }

    /// Deletes the old link and deploys the pinned commits under a new one, keeping its access and expiry. A link with an
    /// e-mail list gets the list he just confirmed on the sheet, never one read silently from the project's file.
    func redeployTestLink(_ id: String, emails confirmed: [String] = []) {
        guard testLink.work[id] == nil, canEditDeliverables, let d = book.deliverables.first(where: { $0.id == id }),
              let old = devStage(d)?.testLink else { return }
        let pins = testLinkPins(d), support = AppModel.support, project = d.project
        let emails = old.mode == .emails ? normalizedTestLinkEmails(confirmed) : []
        guard !pins.isEmpty else { return }
        if old.mode == .emails, emails.isEmpty {
            say(String(localized: "Add at least one e-mail address.", table: "TestLink", bundle: .cherry))
            return
        }
        testLink.work[id] = TestLinkWork(kind: .deploy, since: Date()); testLink.errors[id] = nil
        Task {
            let result = await testLinkCall(support) { try $0.redeploy(id: old.id, pins: pins, emails: emails, now: Date()) }
            testLink.work[id] = nil
            switch result {
            case .success(let link):
                if old.mode == .emails { saveEmails(emails, project: project) }
                recordDeployed(id, link: link)
            case .failure(let error):
                testLink.errors[id] = testLinkSentence(error)
                say(testLinkSentence(error))
                // A redeploy deletes the old link first; read where it got to.
                readTestLinkStatus(id, opening: true)
            }
        }
    }

    func extendTestLink(_ id: String, by: TestLinkExpiry) {
        guard testLink.work[id] == nil, canEditDeliverables, let d = book.deliverables.first(where: { $0.id == id }),
              let link = devStage(d)?.testLink else { return }
        let support = AppModel.support
        testLink.work[id] = TestLinkWork(kind: .extend, since: Date())
        Task {
            let result = await testLinkCall(support) { try $0.extend(id: link.id, by: by, now: Date()) }
            testLink.work[id] = nil
            switch result {
            case .success(let date): edit { $0.change(id) { $0.setTestLinkExpiry(id: link.id, to: date) } }
            case .failure(let error): say(testLinkSentence(error))
            }
        }
    }

    /// Delete, or Try again after a delete that failed, on the current link or (`linkID`) an earlier one.
    func deleteTestLink(_ id: String, linkID: String? = nil) {
        guard testLink.work[id] == nil, canEditDeliverables, let d = book.deliverables.first(where: { $0.id == id }),
              let target = linkID ?? devStage(d)?.testLink?.id else { return }
        var started = false
        changeTestLinks(id) { started = $0.startTestLinkDelete(id: target, now: Date()) }
        guard started else { return }
        testLink.work[id] = TestLinkWork(kind: .delete, since: Date())
        Task {
            await runTestLinkDelete(id, linkID: target)
            testLink.work[id] = nil
        }
    }

    /// CF-632: approving dev ends its test link. `approveStage` picked the link in the same change that recorded the
    /// approval (which shows it deleting); this asks the account to delete it. The vault hears of it once it ends.
    func deleteTestLinkOnApproval(_ id: String, linkID: String) {
        Task { await tearDownTestLink(id, linkID: linkID) }
    }

    /// A deploy's new link goes on the stage. One that finished after dev was decided is followed as deleting and deleted
    /// through the same teardown, so a failure shows on the stage.
    private func recordDeployed(_ id: String, link: TestLink) {
        var kept = false
        changeTestLinks(id) { kept = $0.recordTestLink(link, now: Date()) }
        if !kept { Task { await tearDownTestLink(id, linkID: link.id) } }
    }

    /// Deletes a link nobody may be watching (dev approved, or a deploy that finished after it) and follows it every 15 s
    /// for up to 30 minutes, with or without the panel open, so its end (and the vault event) is seen.
    private func tearDownTestLink(_ id: String, linkID: String) async {
        await runTestLinkDelete(id, linkID: linkID)
        let until = Date().addingTimeInterval(30 * 60)
        while Date() < until, !Task.isCancelled {
            let state = book.deliverables.first { $0.id == id }?.devTestLinks.first { $0.id == linkID }?.state
            guard state == .deleting else { return }
            try? await Task.sleep(for: .seconds(testLinkPollSeconds))
            readTestLinkStatus(id)
        }
    }

    /// Asks the account to delete `linkID` and writes the answer on the stage: gone, still deleting (polled until it ends),
    /// or the sentence of a delete that could not start.
    private func runTestLinkDelete(_ id: String, linkID: String) async {
        testLink.deleting.insert(linkID)
        let result = await testLinkCall(AppModel.support) { try $0.delete(id: linkID, now: Date()) }
        testLink.deleting.remove(linkID)
        let now = Date()
        switch result {
        case .success(.deleted):
            changeTestLinks(id) { $0.markTestLinkDeleted(id: linkID, now: now) }
        case .success:
            changeTestLinks(id) { $0.applyTestLinkStatus(SandboxStatus(id: linkID, state: .deleting), readAt: now, now: now) }
        case .failure(let error):
            let sentence = testLinkSentence(error)
            changeTestLinks(id) { $0.markTestLinkDeleteFailed(id: linkID, reason: sentence, now: now) }
        }
    }

    // MARK: Status and cost

    /// Every 15 s while the panel is open (`opening` on the first tick): statuses first, applied as they come, and apart
    /// from them, at most hourly per link, costs.
    func tickTestLink(_ id: String, opening: Bool = false) {
        guard !sample, hasTestLinkEnvironment else { return }
        readTestLinkStatus(id, opening: opening)
        readTestLinkCosts(id)
    }

    /// Reads the status of the links that build, are being deleted or are past their expiry (`opening`: the current link
    /// too, so an expired or deleted one never stays offered) and applies each at once. Each read keeps the time it
    /// began, so one begun before a delete started is dropped.
    func readTestLinkStatus(_ id: String, opening: Bool = false) {
        guard !sample, let d = book.deliverables.first(where: { $0.id == id }) else { return }
        let links = testLinksToRead(d, opening: opening, now: Date()).map(\.id).filter { !testLink.deleting.contains($0) }
        guard !links.isEmpty, testLink.reads.begin(id, opening: opening) else { return }
        let support = AppModel.support
        Task {
            // An opening read asked meanwhile runs now, so the current link is read once the panel opened.
            defer { if testLink.reads.end(id) { readTestLinkStatus(id, opening: true) } }
            for linkID in links {
                let readAt = Date()
                guard case .success(let status) = await testLinkCall(support, { try $0.status(id: linkID) }) else { continue }
                changeTestLinks(id) { $0.applyTestLinkStatus(status.sandboxStatus, readAt: readAt, now: Date()) }
            }
        }
    }

    private func readTestLinkCosts(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }) else { return }
        for link in d.devTestLinks where testLinkCostDue(link, lastAsked: testLink.costAt[link.id], now: Date()) {
            Task { await askTestLinkCost(id, linkID: link.id) }
        }
    }

    /// One Cost Explorer request for `linkID` (none while another is on its way), written into the book.
    private func askTestLinkCost(_ id: String, linkID: String) async {
        guard !testLink.costReading.contains(linkID) else { return }
        testLink.costReading.insert(linkID)
        testLink.costAt[linkID] = Date()
        defer { testLink.costReading.remove(linkID) }
        guard case .success(let cost) = await testLinkCall(AppModel.support, { try $0.cost(id: linkID, now: Date()) }) else { return }
        changeTestLinks(id) { $0.setTestLinkCost(id: linkID, cost: cost) }
    }

    /// After a link ends its cost keeps coming in, with or without the panel open: asked now, then every 6 hours for up
    /// to 3 days, until final. Each step it moves (first estimate, final) is its own vault event.
    private func followTestLinkCost(_ id: String, linkID: String) {
        Task {
            let started = Date()
            while !Task.isCancelled {
                guard let link = book.deliverables.first(where: { $0.id == id })?.devTestLinks.first(where: { $0.id == linkID }) else { return }
                if case .final = link.cost { return }
                // A deleted link: 3 days from when it reached deleted, the same window that keeps its record.
                let until = link.state == .deleted ? testLinkCostFollowUntil(link) : started.addingTimeInterval(testLinkCostFollowSeconds)
                guard Date() < until else { return }
                if testLinkCostDue(link, lastAsked: testLink.costAt[linkID], now: Date()) { await askTestLinkCost(id, linkID: linkID) }
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }

    // MARK: Plumbing

    /// Every change to a test link goes through here: when a link reaches deleted or deleteFailed, the vault gets the
    /// event with its time to ready, cost so far and access (never an address); a cost that comes in after that gets its own.
    private func changeTestLinks(_ id: String, _ body: (inout Deliverable) -> Void) {
        let before = book.deliverables.first { $0.id == id }
        edit { $0.change(id, body) }
        guard let after = book.deliverables.first(where: { $0.id == id }) else { return }
        for link in testLinksEnded(before: before, after: after) {
            vaultAdd(testLinkDeletedEvent(after, link: link, failure: link.state == .deleteFailed ? link.failure ?? "" : nil, at: Date()))
            followTestLinkCost(id, linkID: link.id)
        }
        for link in testLinkCostsSettled(before: before, after: after) { vaultAdd(testLinkCostEvent(after, link: link, at: Date())) }
    }

    private func saveEmails(_ emails: [String], project: String) {
        do { try saveTestLinkEmails(emails, support: AppModel.support, project: project) } catch {
            say(String(localized: "The e-mail list could not be saved on this Mac: \(error.localizedDescription)", table: "TestLink", bundle: .cherry))
        }
    }

    /// Runs one TestLinkCloud call off the main thread, with the profile and stacks from environment.json.
    private func testLinkCall<T: Sendable>(_ support: URL, _ body: @escaping @Sendable (TestLinkCloud) throws -> T) async -> Result<T, Error> {
        await Task.detached {
            Result {
                let cloud = TestLinkCloud(runner: ProcessRunner(environment: ToolPaths().childEnvironment()),
                                          environment: try TestLinkEnvironment.read(support: support))
                return try body(cloud)
            }
        }.value
    }

    private func testLinkSentence(_ error: Error) -> String { (error as? TestLinkError)?.sentence ?? error.localizedDescription }
}
