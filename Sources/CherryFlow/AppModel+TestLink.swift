import CherryCore
import Foundation

// CF-632: the dev stage's test link in the app. TestLinkScreen (CherryCore) decides what the panel shows; this file runs
// the cloud calls of TestLinkCloud (CF-631) off the main thread and writes what they return into the book. E-mail
// addresses are kept only in test-link-emails/<project>.json on this Mac: never in the book, a card, the vault or a log.

struct TestLinkState {
    /// The cloud call running per deliverable.
    var work: [String: TestLinkWork] = [:]
    /// The sentence of the last deploy or redeploy that failed, per deliverable.
    var errors: [String: String] = [:]
    /// Deliverables whose status read is on its way, so two polls never overlap.
    var reading: Set<String> = []
    /// When each link's cost was last asked of Cost Explorer (each request is billed), by link id.
    var costAt: [String: Date] = [:]
}

/// Cost Explorer is asked at most this often per link.
private let testLinkCostEvery: TimeInterval = 3600

extension AppModel {
    func devStage(_ d: Deliverable) -> Stage? { d.stages.first { $0.kind == .dev && $0.decided != .skipped } }

    /// The commits pinned now on the dev stage's card.
    func testLinkPins(_ d: Deliverable) -> [String] {
        guard let card = devStage(d)?.card else { return [] }
        return pinsIn(stageNote(card))
    }

    func testLinkScreen(for d: Deliverable, now: Date) -> TestLinkScreen? {
        guard !sample else { return nil }
        return CherryCore.testLinkScreen(devStage(d), currentPins: testLinkPins(d), hasEnvironment: testLinkEnvironmentExists(support: AppModel.support),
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
                if mode == .emails { try? saveTestLinkEmails(list, support: support, project: project) }
                var kept = false
                edit { $0.change(id) { kept = $0.recordTestLink(link) } }
                // The stage was decided while it deployed: nothing would ever delete this sandbox, so delete it now.
                if !kept { _ = await testLinkCall(support) { try $0.delete(id: link.id, now: Date()) } }
            case .failure(let error):
                testLink.errors[id] = testLinkSentence(error)
            }
        }
    }

    /// Deletes the old link and deploys the pinned commits under a new one, keeping its access and expiry.
    func redeployTestLink(_ id: String) {
        guard testLink.work[id] == nil, canEditDeliverables, let d = book.deliverables.first(where: { $0.id == id }),
              let old = devStage(d)?.testLink else { return }
        let pins = testLinkPins(d), support = AppModel.support
        let emails = old.mode == .emails ? savedTestLinkEmails(d.project) : []
        guard !pins.isEmpty else { return }
        if old.mode == .emails, emails.isEmpty {
            say(String(localized: "The e-mail list for this project is gone. Delete the link and deploy a new one.", table: "TestLink", bundle: .cherry))
            return
        }
        testLink.work[id] = TestLinkWork(kind: .deploy, since: Date()); testLink.errors[id] = nil
        Task {
            let result = await testLinkCall(support) { try $0.redeploy(id: old.id, pins: pins, emails: emails, now: Date()) }
            testLink.work[id] = nil
            switch result {
            case .success(let link):
                var kept = false
                edit { $0.change(id) { kept = $0.recordTestLink(link) } }
                if !kept { _ = await testLinkCall(support) { try $0.delete(id: link.id, now: Date()) } }
            case .failure(let error):
                testLink.errors[id] = testLinkSentence(error)
                say(testLinkSentence(error))
                // A redeploy deletes the old link first; read where it got to.
                refreshTestLink(id, force: true)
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

    /// Delete, or Try again after a delete that failed.
    func deleteTestLink(_ id: String) {
        guard testLink.work[id] == nil, canEditDeliverables, let d = book.deliverables.first(where: { $0.id == id }),
              let link = devStage(d)?.testLink else { return }
        testLink.work[id] = TestLinkWork(kind: .delete, since: Date())
        edit { $0.change(id) { $0.markTestLinkDeleting(now: Date()) } }
        Task {
            _ = await runTestLinkDelete(id, linkID: link.id)
            testLink.work[id] = nil
        }
    }

    /// CF-632: approving dev ends its test link. The book already shows it deleting (`approveStage` in CherryCore); this
    /// asks the account to delete it and writes the event, with time to ready and cost, to the vault. A delete that could
    /// not start shows on the stage with its reason.
    func deleteTestLinkOnApproval(_ id: String, linkID: String) {
        let support = AppModel.support
        Task {
            let failure = await runTestLinkDelete(id, linkID: linkID)
            let cost = await testLinkCall(support) { try $0.cost(id: linkID, now: Date()) }
            if case .success(let c) = cost { testLink.costAt[linkID] = Date(); setTestLinkCost(id, linkID: linkID, cost: c) }
            guard let d = book.deliverables.first(where: { $0.id == id }), let link = devStage(d)?.testLink, link.id == linkID else { return }
            vaultAdd(testLinkDeletedEvent(d, link: link, failure: failure, at: Date()))
        }
    }

    /// Nil when the account took the delete, or its sentence (also written on the stage).
    private func runTestLinkDelete(_ id: String, linkID: String) async -> String? {
        let result = await testLinkCall(AppModel.support) { try $0.delete(id: linkID, now: Date()) }
        switch result {
        case .success(let state):
            if state == .deleted { edit { $0.change(id) { $0.updateTestLink(from: [SandboxStatus(id: linkID, state: .deleted)], now: Date()) } } }
            return nil
        case .failure(let error):
            let sentence = testLinkSentence(error)
            edit { $0.change(id) { $0.markTestLinkDeleteFailed(id: linkID, reason: sentence, now: Date()) } }
            return sentence
        }
    }

    // MARK: Status

    /// Reads the link's status (and, at most hourly, its cost) and writes it into the book. The panel calls it every 15 s
    /// while the link builds or is being deleted; `force` reads the status once outside that.
    func refreshTestLink(_ id: String, force: Bool = false) {
        guard !sample, !testLink.reading.contains(id), let d = book.deliverables.first(where: { $0.id == id }),
              let link = devStage(d)?.testLink, force || link.state == .building || link.state == .deleting || link.state == .ready else { return }
        let support = AppModel.support
        let wantsCost: Bool = {
            if case .final = link.cost { return false }
            return Date().timeIntervalSince(testLink.costAt[link.id] ?? .distantPast) > testLinkCostEvery
        }()
        testLink.reading.insert(id)
        Task {
            defer { testLink.reading.remove(id) }
            guard case .success(let status) = await testLinkCall(support, { try $0.status(id: link.id) }) else { return }
            var update = status.sandboxStatus
            update.deploy = link.deploy
            // Cost Explorer has something to say only once the link has run for a while.
            if wantsCost, status.state != .building {
                testLink.costAt[link.id] = Date()
                if case .success(let cost) = await testLinkCall(support, { try $0.cost(id: link.id, now: Date()) }) { update.cost = cost }
            }
            edit { $0.change(id) { $0.updateTestLink(from: [update], now: Date()) } }
        }
    }

    private func setTestLinkCost(_ id: String, linkID: String, cost: TestLinkCost) {
        guard let d = book.deliverables.first(where: { $0.id == id }), let link = devStage(d)?.testLink, link.id == linkID else { return }
        edit { $0.change(id) { $0.updateTestLink(from: [SandboxStatus(id: linkID, deploy: link.deploy, state: link.state, cost: cost)], now: Date()) } }
    }

    // MARK: Plumbing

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
