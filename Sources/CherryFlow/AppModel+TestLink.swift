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
    /// Deliverables whose status reads are on their way, so two polls never overlap.
    var reading: Set<String> = []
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
                readTestLinkStatus(id, force: true)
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

    /// Every 15 s while the panel is open: the status of links that build or are being deleted, and, apart from it and at
    /// most hourly, the current link's cost.
    func tickTestLink(_ id: String) {
        guard !sample, hasTestLinkEnvironment else { return }
        readTestLinkStatus(id)
        readTestLinkCost(id)
    }

    /// Reads the status of the links that build or are being deleted (`force`: the current link too) and applies each at
    /// once. Each read keeps the time it began, so one begun before a delete started is dropped.
    func readTestLinkStatus(_ id: String, force: Bool = false) {
        guard !sample, !testLink.reading.contains(id), let d = book.deliverables.first(where: { $0.id == id }) else { return }
        var links = testLinksToPoll(d).map(\.id)
        if force, let current = devStage(d)?.testLink?.id, !links.contains(current) { links.append(current) }
        links.removeAll { testLink.deleting.contains($0) }
        guard !links.isEmpty else { return }
        let support = AppModel.support
        testLink.reading.insert(id)
        Task {
            defer { testLink.reading.remove(id) }
            for linkID in links {
                let readAt = Date()
                guard case .success(let status) = await testLinkCall(support, { try $0.status(id: linkID) }) else { continue }
                changeTestLinks(id) { $0.applyTestLinkStatus(status.sandboxStatus, readAt: readAt, now: Date()) }
            }
        }
    }

    private func readTestLinkCost(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }), let link = devStage(d)?.testLink,
              !testLink.costReading.contains(link.id), testLinkCostDue(link, lastAsked: testLink.costAt[link.id], now: Date()) else { return }
        let support = AppModel.support, linkID = link.id
        testLink.costReading.insert(linkID)
        testLink.costAt[linkID] = Date()
        Task {
            defer { testLink.costReading.remove(linkID) }
            guard case .success(let cost) = await testLinkCall(support, { try $0.cost(id: linkID, now: Date()) }) else { return }
            changeTestLinks(id) { $0.setTestLinkCost(id: linkID, cost: cost) }
        }
    }

    // MARK: Plumbing

    /// Every change to a test link goes through here: when a link reaches deleted or deleteFailed, the vault gets the
    /// event with its time to ready, cost and access (never an address).
    private func changeTestLinks(_ id: String, _ body: (inout Deliverable) -> Void) {
        let before = book.deliverables.first { $0.id == id }
        edit { $0.change(id, body) }
        guard let after = book.deliverables.first(where: { $0.id == id }) else { return }
        for link in testLinksEnded(before: before, after: after) {
            vaultAdd(testLinkDeletedEvent(after, link: link, failure: link.state == .deleteFailed ? link.failure ?? "" : nil, at: Date()))
        }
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
