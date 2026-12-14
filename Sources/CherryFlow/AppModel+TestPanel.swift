import AppKit
import CherryCore
import Foundation

// Step 12, part D: the test panel's model side (specs/step-12-test-panel-decisions.md).
// Compiled on Linux by specs/linux-check: no SwiftUI here.

/// Whether Open it…'s address answers. Only http(s) links are checked (HEAD, 3 s).
/// `notCheckedHTTP`: a plain http address off the local network, which App Transport Security does not let the app reach.
enum LinkState: Equatable { case notChecked, checking, answers, noAnswer(String), notWeb, notCheckedHTTP }

/// What the panel needs that is not in the deliverable book.
struct TestPanelState {
    var links: [String: LinkState] = [:]       // by link
    var wording: Set<String> = []              // deliverables whose wording a helper is writing
    var suggesting: Set<String> = []           // deliverables whose scenarios a helper is suggesting
    var problems: [String: String] = [:]       // what failed, by deliverable, shown in the panel
}

/// Bookkeeping no screen shows, so changing it must not redraw anything.
@MainActor private var linkCheckedAt: [String: Date] = [:]
/// The wording key a helper failed on, by deliverable: not tried again for that key until he asks.
@MainActor private var wordingFailedFor: [String: String] = [:]
/// Deliverables a helper was asked to suggest scenarios for, until he asks again.
@MainActor private var suggestTried: Set<String> = []

/// Image files he may add as screenshots.
private let screenshotTypes: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "tiff"]

/// `S2-20261212-130700-1.png`: the scenario, when, and a number that makes it new in `folder`.
private func screenshotName(scenario: String, at: Date, ext: String, taken: (String) -> Bool) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
    let id = String(scenario.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(12))
    var n = 1
    while taken("\(id.isEmpty ? "S" : id)-\(f.string(from: at))-\(n).\(ext)") { n += 1 }
    return "\(id.isEmpty ? "S" : id)-\(f.string(from: at))-\(n).\(ext)"
}

/// The path with symlinks resolved, and whether it lies inside `folder` (also resolved).
private func isInside(_ path: String, _ folder: URL) -> Bool {
    let p = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
    return p.hasPrefix(base.hasSuffix("/") ? base : base + "/")
}

extension AppModel {
    static let testShots = AppModel.support.appendingPathComponent("test-shots")
    /// `--sample` keeps its screenshots in a temporary folder, never in Application Support.
    static let sampleShots = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-sample-shots")
    var shotsFolder: URL { sample ? AppModel.sampleShots : AppModel.testShots }
    static let proofFolder = AppModel.support.appendingPathComponent("proof")

    /// A stage waits but its note is not among the comments read so far.
    func noteUnread(_ d: Deliverable) -> Bool {
        guard let card = d.awaiting?.card else { return false }
        return stageNote(card).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The note of the stage waiting for him, read. Nil when no stage waits.
    func testNote(_ d: Deliverable) -> StageNote? { d.awaiting?.card.map { parseStageNote(stageNote($0)) } }

    /// The plan for this deliverable now, from its stage note and cached wording.
    func testPlan(_ d: Deliverable) -> TestPlan { CherryCore.testPlan(d, note: testNote(d), settings: projectBook.projects[d.project]) }
    /// His results against that plan, after a pins check (decision 6).
    func testRun(_ d: Deliverable) -> TestRun? {
        let plan = testPlan(d)
        guard let run = d.testRun, run.stage == plan.stage, run.round == plan.round else { return nil }
        return run
    }
    /// What they add up to.
    func testOutcome(_ d: Deliverable) -> TestOutcome { CherryCore.testOutcome(testRun(d), plan: testPlan(d)) }

    private func deliverable(_ id: String) -> Deliverable? { book.deliverables.first { $0.id == id } }

    // MARK: In step with the board

    /// From `followDeliverables`: runs follow new pins, and wording and suggested scenarios start in the background.
    func followTests() {
        for d in book.deliverables {
            let plan = testPlan(d)
            if plan.phase == .testing, d.testRun != nil { edit { $0.syncTestRun(d.id, plan: plan) } }
            guard !sample else { continue }
            startWording(d, plan: plan)
            startSuggesting(d)
        }
    }

    // MARK: His results

    /// One scenario's result. `saw` is required for Doesn't work (the view enforces it), optional for Couldn't try.
    func mark(_ id: String, scenario: String, _ result: ScenarioResult, saw: String = "") {
        guard let d = deliverable(id) else { return }
        let plan = testPlan(d)
        edit { $0.record(id, scenario: scenario, result: result, saw: saw, plan: plan, now: Date()) }
    }

    /// A dragged or chosen image file, copied to test-shots.
    func addScreenshot(_ id: String, scenario: String, file: URL) {
        let ext = file.pathExtension.lowercased()
        guard screenshotTypes.contains(ext) else { say(String(localized: "Only images can be added: png, jpg, gif, heic or tiff.", table: "AppMessages", bundle: .cherry)); return }
        // A link or anything but a plain file is refused: only what he sees in the Finder is copied.
        let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        guard let values, values.isSymbolicLink != true, values.isRegularFile == true, let size = values.fileSize else { say(String(localized: "\(file.lastPathComponent) is not a plain image file.", table: "AppMessages", bundle: .cherry)); return }
        guard size < 20_000_000 else { say(String(localized: "\(file.lastPathComponent) is over 20 MB.", table: "AppMessages", bundle: .cherry)); return }
        saveScreenshot(id, scenario: scenario, ext: ext) { try FileManager.default.copyItem(at: file, to: $0) }
    }
    /// A pasted image (PNG data), saved to test-shots.
    func addScreenshot(_ id: String, scenario: String, png: Data) {
        guard png.count < 20_000_000 else { say(String(localized: "The pasted image is over 20 MB.", table: "AppMessages", bundle: .cherry)); return }
        saveScreenshot(id, scenario: scenario, ext: "png") { try png.write(to: $0, options: .atomic) }
    }

    private func saveScreenshot(_ id: String, scenario: String, ext: String, _ write: (URL) throws -> Void) {
        guard let d = deliverable(id) else { return }
        let plan = testPlan(d)
        guard plan.phase == .testing, plan.items.contains(where: { $0.id == scenario }) else { return }
        let folder = shotsFolder.appendingPathComponent(safeName(id))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = screenshotName(scenario: scenario, at: Date(), ext: ext) { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
            let target = folder.appendingPathComponent(name)
            try write(target)
            let had = testRun(d)?.checks.first { $0.scenario == scenario }?.screenshots ?? []
            edit { $0.setScreenshots(id, scenario: scenario, paths: had + [target.path], plan: plan) }
        } catch { say(String(localized: "The screenshot was not saved: \(error.localizedDescription)", table: "AppMessages", bundle: .cherry)) }
    }

    func removeScreenshot(_ id: String, scenario: String, path: String) {
        guard let d = deliverable(id) else { return }
        let plan = testPlan(d)
        let had = testRun(d)?.checks.first { $0.scenario == scenario }?.screenshots ?? []
        edit { $0.setScreenshots(id, scenario: scenario, paths: had.filter { $0 != path }, plan: plan) }
        if isInside(path, shotsFolder) { try? FileManager.default.removeItem(atPath: path) } // the app's own copy
    }

    /// A file the panel may show as an image: an existing image file under test-shots or the proof folder. Nil for anything else.
    func imageURL(_ path: String) -> URL? {
        guard path.hasPrefix("/") || path.hasPrefix("~") else { return nil }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
        guard screenshotTypes.contains(url.pathExtension.lowercased()), FileManager.default.fileExists(atPath: url.path),
              isInside(url.path, shotsFolder) || isInside(url.path, AppModel.proofFolder) else { return nil }
        return url
    }

    /// A deliverable id as a folder name.
    private func safeName(_ id: String) -> String {
        let s = String(id.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" })
        return s.isEmpty ? "deliverable" : s
    }

    // MARK: Approve and send back

    /// Approve: every scenario works, or `without` holds his reason for those that couldn't be tried (decision 4).
    func approveTested(_ id: String, without reason: String? = nil) {
        guard let d = deliverable(id) else { return }
        let plan = testPlan(d)
        guard plan.phase == .testing else { say(String(localized: "Nothing waits for your results yet.", table: "AppMessages", bundle: .cherry)); return }
        guard !noteUnread(d) else { say(String(localized: "The stage note is not read yet. Try again in a moment.", table: "AppMessages", bundle: .cherry)); return }
        guard !stalePins(d, plan: plan) else { return }
        switch testOutcome(d) {
        case .allWork: break
        case .someCouldntTry(let ids):
            let why = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !why.isEmpty else { say(ids.count == 1 ? String(localized: "Say why \(ids.joined(separator: ", ")) couldn't be tried, or try it first.", table: "AppMessages", bundle: .cherry) : String(localized: "Say why \(ids.joined(separator: ", ")) couldn't be tried, or try them first.", table: "AppMessages", bundle: .cherry)); return }
            var kept = false
            edit { kept = $0.approveWithout(id, reason: why, plan: plan) }
            guard kept else { say(String(localized: "The reason was not saved, so nothing was approved.", table: "AppMessages", bundle: .cherry)); return }
        case .untested(let ids): say(String(localized: "Not tried yet: \(ids.joined(separator: ", ")).", table: "AppMessages", bundle: .cherry)); return
        case .someDontWork(let ids): say(ids.count == 1 ? String(localized: "\(ids.joined(separator: ", ")) doesn't work: send it back, or change the result.", table: "AppMessages", bundle: .cherry) : String(localized: "\(ids.joined(separator: ", ")) don't work: send it back, or change the result.", table: "AppMessages", bundle: .cherry)); return
        }
        guard let after = deliverable(id) else { return }
        let line = inFeatureLanguage(after.outputLanguage, translations: Localization.coreTextHook(for: after.outputLanguage)) {
            resultsLine(testRun(after) ?? TestRun(stage: plan.stage, round: plan.round, pins: plan.pins), plan: plan)
        }
        if after.awaiting != nil { approveStage(id, results: line, pins: plan.pins, link: plan.link) } else { accept(id) }
    }

    /// Decision 8: one reject with every failure, then one fix card.
    func sendBack(_ id: String) {
        guard let d = deliverable(id) else { return }
        let plan = testPlan(d)
        guard plan.phase == .testing else { return }
        guard !noteUnread(d) else { say(String(localized: "The stage note is not read yet. Try again in a moment.", table: "AppMessages", bundle: .cherry)); return }
        guard !stalePins(d, plan: plan) else { return }
        guard case .someDontWork(let ids) = testOutcome(d), let run = testRun(d) else { say(String(localized: "Nothing is marked Doesn't work.", table: "AppMessages", bundle: .cherry)); return }
        let unsaid = ids.filter { id in run.checks.first { $0.scenario == id }?.saw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true }
        guard unsaid.isEmpty else { say(String(localized: "Say what you saw for \(unsaid.joined(separator: ", ")) first.", table: "AppMessages", bundle: .cherry)); return }
        let (report, line) = inFeatureLanguage(d.outputLanguage, translations: Localization.coreTextHook(for: d.outputLanguage)) {
            (failureReport(d, run: run, plan: plan), resultsLine(run, plan: plan))
        }
        if d.awaiting != nil { rejectStage(id, report, results: line, pins: plan.pins) }
        else if complain(id, report) { edit { $0.endTestRun(id) } } // the complaint keeps what failed; the next ready plan starts fresh
    }

    /// Decision 6: results recorded against other pins are reset first, and nothing is decided on them.
    private func stalePins(_ d: Deliverable, plan: TestPlan) -> Bool {
        guard !plan.pins.isEmpty, let run = testRun(d), run.pins != plan.pins else { return false }
        edit { $0.syncTestRun(d.id, plan: plan) }
        say(String(localized: "New commits arrived; your results were reset", table: "AppMessages", bundle: .cherry))
        return true
    }

    // MARK: Open it…

    /// Open it…: the plan's link, a web address or a local path.
    func openTestLink(_ d: Deliverable) {
        guard let link = testPlan(d).link?.trimmingCharacters(in: .whitespacesAndNewlines), !link.isEmpty else { say(String(localized: "The stage gave no address to open.", table: "AppMessages", bundle: .cherry)); return }
        if let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            if sample { say(String(localized: "Sample board: this would open \(url.host ?? String(localized: "a page", table: "AppMessages", bundle: .cherry))", table: "AppMessages", bundle: .cherry)) } else { NSWorkspace.shared.open(url) }
            return
        }
        let path = link.hasPrefix("file:") ? URL(string: link)?.path : link.hasPrefix("/") || link.hasPrefix("~") ? (link as NSString).expandingTildeInPath : nil
        if let path, FileManager.default.fileExists(atPath: path) {
            if sample { say(String(localized: "Sample board: this would open \(path)", table: "AppMessages", bundle: .cherry)) } else { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        say(String(localized: "Copied the address: open it where it runs", table: "AppMessages", bundle: .cherry))
    }

    private func webLink(_ d: Deliverable) -> (link: String, url: URL)? {
        guard let link = testPlan(d).link?.trimmingCharacters(in: .whitespacesAndNewlines), let url = URL(string: link),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return (link, url)
    }

    func linkState(_ d: Deliverable) -> LinkState {
        guard let web = webLink(d) else { return .notWeb }
        if blockedByATS(web.url) { return .notCheckedHTTP }
        return testPanel.links[web.link] ?? .notChecked
    }

    /// HEAD with a 3 s limit. Any HTTP status means it answers (a 401 still means it is up). Not again within a minute.
    func checkLink(_ d: Deliverable) {
        guard let (link, url) = webLink(d), !blockedByATS(url) else { return }
        if testPanel.links[link] == .checking { return }
        if let at = linkCheckedAt[link], Date().timeIntervalSince(at) < 60 { return }
        linkCheckedAt[link] = Date()
        if sample { testPanel.links[link] = url.host == "localhost" ? .answers : .noAnswer(String(localized: "No answer in 3 seconds. (Sample board: nothing was checked.)", table: "AppMessages", bundle: .cherry)); return }
        testPanel.links[link] = .checking
        Task {
            let state = await AppModel.head(url)
            testPanel.links[link] = state
        }
    }

    private nonisolated static let linkSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 3; c.timeoutIntervalForResource = 3
        return URLSession(configuration: c)
    }()

    private nonisolated static func head(_ url: URL) async -> LinkState {
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await linkSession.data(for: request)
            return response is HTTPURLResponse ? .answers : .noAnswer(String(localized: "It gave no HTTP answer.", table: "AppMessages", bundle: .cherry))
        } catch {
            switch (error as? URLError)?.code {
            case .timedOut?: return .noAnswer(String(localized: "No answer in 3 seconds.", table: "AppMessages", bundle: .cherry))
            case .appTransportSecurityRequiresSecureConnection?: return .notCheckedHTTP
            default: return .noAnswer(error.localizedDescription)
            }
        }
    }

    /// App Transport Security lets the app reach plain http only on the local network (NSAllowsLocalNetworking in
    /// build-app.sh): localhost, IP addresses, names without a dot and `.local`. Any other http host is not checked.
    private func blockedByATS(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased() else { return false }
        let ip = host.contains(":") || host.split(separator: ".").count == 4 && host.split(separator: ".").allSatisfy { UInt8($0) != nil }
        return !(host == "localhost" || host.hasSuffix(".localhost") || ip || !host.contains(".") || host.hasSuffix(".local"))
    }

    // MARK: Haiku's wording (decision 2)

    /// Starts the wording for a plan being tested whose cached wording is for other pins or scenarios. Once per key.
    private func startWording(_ d: Deliverable, plan: TestPlan) {
        // A note not read yet would give wording for no pins; the cached wording stays until it is read.
        guard plan.phase == .testing, !plan.items.isEmpty, !plan.items.contains(where: \.suggested), !testPanel.wording.contains(d.id), !noteUnread(d) else { return }
        let note = testNote(d), key = wordingKey(d, note: note)
        guard d.wording?.key != key, wordingFailedFor[d.id] != key else { return }
        let id = d.id, ids = plan.items.map(\.id), cards = helperCards(d.project, d.feature)
        testPanel.wording.insert(id)
        testPanel.problems[id] = nil
        Task {
            defer { testPanel.wording.remove(id) }
            var thread: String?
            do {
                let started = try await startHaiku(testWordingPrompt(d, note: note, cards: cards), cards: cards, title: "\(d.feature) test plan")
                thread = started
                let first = try await answer(in: started)
                var read = parseTestWording(first, scenarios: ids, key: key)
                if read.wording == nil, !read.problems.isEmpty {
                    let turns = await readTalk(started)?.turns.count ?? 1
                    try await sendToHelper(testWordingFixRequest(read.problems), thread: started)
                    read = parseTestWording(try await nextAnswer(in: started, after: turns), scenarios: ids, key: key)
                }
                if let wording = read.wording { edit { $0.setWording(id, wording) } }
                else { failWording(id, key: key, shownTestWordingProblem(read.problems.first)) }
            } catch { failWording(id, key: key, "\(error)") }
            if let thread { settleHelper(thread) }
        }
    }

    private func failWording(_ id: String, key: String, _ problem: String) {
        wordingFailedFor[id] = key
        testPanel.problems[id] = String(localized: "The helper's wording could not be used: \(problem). The plan below is complete without it.", table: "AppMessages", bundle: .cherry)
    }

    /// "Write the wording again" after a failure. Also asks again for suggested scenarios that failed.
    func retryWording(_ id: String) {
        testPanel.problems[id] = nil
        wordingFailedFor[id] = nil
        suggestTried.remove(id)
        guard !sample, let d = deliverable(id) else { return }
        startWording(d, plan: testPlan(d))
        startSuggesting(d)
    }

    // MARK: Suggested scenarios (decision 7)

    /// A deliverable described by hand that is now to be tested: a helper proposes its scenarios. Once until he asks again.
    private func startSuggesting(_ d: Deliverable) {
        let testing = d.awaiting != nil || (d.stages.isEmpty && d.status == .ready)
        guard d.scenarios.isEmpty, testing, !testPanel.suggesting.contains(d.id), suggestTried.insert(d.id).inserted else { return }
        let id = d.id, cards = helperCards(d.project, d.feature)
        testPanel.suggesting.insert(id)
        testPanel.problems[id] = nil
        Task {
            defer { testPanel.suggesting.remove(id) }
            var thread: String?
            do {
                let started = try await startHaiku(scenariosPrompt(d, cards: cards), cards: cards, title: "\(d.feature) scenarios")
                thread = started
                let found = parseSuggestedScenarios(try await answer(in: started))
                if found.isEmpty { testPanel.problems[id] = String(localized: "The helper suggested no scenarios you could use. Try it with the deliverable's steps.", table: "AppMessages", bundle: .cherry) }
                else { edit { $0.suggestScenarios(id, found) } }
            } catch { testPanel.problems[id] = String(localized: "The helper could not suggest scenarios: \(error). Try it with the deliverable's steps.", table: "AppMessages", bundle: .cherry) }
            if let thread { settleHelper(thread) }
        }
    }

    /// Decision 7: he keeps the suggested scenarios, edited or not.
    func keepScenarios(_ id: String, _ scenarios: [AcceptanceScenario]) {
        edit { $0.keepScenarios(id, scenarios) }
        if !sample, let d = deliverable(id) { startWording(d, plan: testPlan(d)) }
    }

    // MARK: Helper threads

    /// A Haiku thread at low effort, the way step 6 starts briefs; a T3 that refuses the effort gets the same request without it.
    private func startHaiku(_ prompt: String, cards: [HelperCard], title: String) async throws -> String {
        guard let helper else { throw Problem(description: String(localized: "The dispatcher's settings could not be read", table: "AppMessages", bundle: .cherry)) }
        guard let repo = cards.lazy.compactMap({ repoLine($0.desc) }).first(where: { helper.repos[$0] != nil }) else { throw Problem(description: String(localized: "None of its cards names a repo the dispatcher knows", table: "AppMessages", bundle: .cherry)) }
        guard let node = Node.find(dispatcher: folder) else { throw Problem(description: String(localized: "The node command was not found", table: "AppMessages", bundle: .cherry)) }
        let project = cards.first.map { parseTitle($0.title).project }
        let said: String
        do { said = try await withAppPick(.brief, repo: repo, project: project) { pick in try await node.run(prompt: prompt) { briefStart(helper, repo: repo, link: title, promptFile: $0, pick: pick) ?? [] } } }
        catch where !isQuotaProblem("\(error)") { said = try await withAppPick(.brief, repo: repo, project: project) { pick in try await node.run(prompt: prompt) { briefStart(helper, repo: repo, link: title, promptFile: $0, effort: nil, pick: pick) ?? [] } } }
        guard let thread = startedThread(said) else { throw Problem(description: String(localized: "T3 did not name the new thread", table: "AppMessages", bundle: .cherry)) }
        return thread
    }

    /// The one fix request, in the same thread.
    private func sendToHelper(_ text: String, thread: String) async throws {
        guard let helper, let node = Node.find(dispatcher: folder) else { throw Problem(description: String(localized: "The dispatcher's settings could not be read", table: "AppMessages", bundle: .cherry)) }
        _ = try await node.run(prompt: text) { helperSend(helper, thread: thread, promptFile: $0) }
    }

    /// The answer of a turn after the first `turns`, once the helper is done. Gives up after ten minutes in all.
    private func nextAnswer(in thread: String, after turns: Int) async throws -> String {
        let begun = Date()
        while Date().timeIntervalSince(begun) < 600 {
            try? await Task.sleep(for: .seconds(4))
            if let talk = await readTalk(thread), !talk.working, talk.turns.count > turns {
                guard let answer = talk.turns.last?.answer else { throw Problem(description: talk.problem ?? String(localized: "the helper gave no answer to the fix request", table: "AppMessages", bundle: .cherry)) }
                return answer
            }
        }
        throw Problem(description: String(localized: "the helper did not answer the fix request in ten minutes", table: "AppMessages", bundle: .cherry))
    }
}
