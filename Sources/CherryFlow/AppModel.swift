import AppKit
import CherryCore
import Observation
import ServiceManagement

enum Screen: String, CaseIterable, Identifiable {
    case overview = "Overview", decisions = "Decisions", board = "Board", backlog = "Backlog", discarded = "Discarded"
    var id: String { rawValue }
}

/// An answer that is on the card and that the dispatcher has not acted on yet, as far as we know.
private struct SentAnswer {
    var window: AnswerWindow
    var title: String
    var at: Date
    var pickedAt: Date?
}

/// Something about an answer the user has to know. It stays until dismissed.
struct AnswerTrouble: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var card: String // Trello id
}

/// Reads the three sources on a schedule and turns them into one snapshot.
/// The only thing it can change is Trello, by adding the user's answer as a comment (`post`).
@MainActor @Observable
final class AppModel {
    static let shared = AppModel(sample: CommandLine.arguments.contains("--sample"))

    private(set) var snapshot = BoardSnapshot()
    private(set) var cycles: [String: CycleTime] = [:] // by project, "" for all
    private(set) var files = Source<DispatcherData>()
    private(set) var trello = Source<[TrelloList]>()
    private(set) var t3 = Source<T3Activity>()
    private(set) var now = Date()
    private(set) var loaded = false
    private(set) var notice: String?
    private(set) var outbox = Outbox() { didSet { saveOutbox() } }
    private(set) var troubles: [AnswerTrouble] = []
    private var sent: [String: SentAnswer] = [:] // by card id
    private(set) var warnings: [String] = [] // what the watcher says is wrong now
    private(set) var notificationProblem: String?
    private var settling: Set<String> = [] // just answered, and still on screen while the choice lights up

    var screen = Screen.overview
    var project: String?
    var topic: String?
    var openTask: String?
    var pickedDecision: String?
    var pickedGroup: String? // shown instead of a decision: a group's reply, or `AppModel.noChecks`
    static let noChecks = "\u{0}no checks"
    var forward = true // which side the next decision comes from
    private(set) var talks: [String: HelperTalk] = [:] // questions to the helper, by card and question, see `choiceKey`
    var talkDrafts: [String: String] = [:]
    var drafts: [String: String] = [:] // typed answers by card id
    private(set) var reviews: [String: FailedReview] = [:] // by card id
    var leftOut: [String: Set<Int>] = [:] // findings the user does not want fixed, by card and question, see `choiceKey`
    var rest: [String: FailedReview.Rest] = [:]

    var folder: String {
        didSet {
            UserDefaults.standard.set(folder, forKey: "dispatcherFolder")
            filesStamp = ""; access = nil; sent = [:]; faults = []; verdicts = [:]
            watcher = Watcher() // another board, so what waits there is not news
            for item in outbox.items where !item.sending {
                _ = outbox.undo(item.id)
                giveBack(item, "This answer was not sent, because the dispatcher folder was changed.")
            }
            hurryTrello()
        }
    }

    let sample: Bool
    /// Opens the main window. Only a view can do that, so the first one to appear puts it here.
    @ObservationIgnored var openMain: () -> Void = {}
    // Bookkeeping. No screen shows these, so changing them must not redraw anything.
    @ObservationIgnored private var started = false
    @ObservationIgnored private var comments: [String: [TrelloComment]] = [:]
    @ObservationIgnored private var commentsSeen: [String: Date] = [:]
    @ObservationIgnored private var access: (reader: TrelloReader, writer: TrelloWriter)?
    @ObservationIgnored private var schedule = PollSchedule()
    @ObservationIgnored private var lastTrello = Date.distantPast
    @ObservationIgnored private var nextTrello = Date.distantPast
    @ObservationIgnored private var helper: HelperSetup?
    @ObservationIgnored private var helperThreads = HelperThreads()
    @ObservationIgnored private var following: Set<String> = [] // conversations being read again and again
    @ObservationIgnored private var verdicts: [String: String] = [:] // complete reviews by T3 thread
    @ObservationIgnored private var verdictsTried: [String: Date] = [:]
    @ObservationIgnored private var trelloBegun = Date.distantPast
    @ObservationIgnored private var watcher = Watcher()
    @ObservationIgnored private var notifier: Notifier?
    @ObservationIgnored private var faults: [DispatcherFault] = []
    @ObservationIgnored private var awakeSince = Date()
    @ObservationIgnored private var lastTick = Date()
    @ObservationIgnored private var freeBytes: Int64?
    @ObservationIgnored private var nextDisk = Date.distantPast
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var nextT3 = Date.distantPast
    @ObservationIgnored private var t3Token: String?
    @ObservationIgnored private var filesStamp = ""
    @ObservationIgnored private var configStamp: String?
    @ObservationIgnored private var unread: Set<String> = []
    @ObservationIgnored private var repos: Set<String>?
    @ObservationIgnored private var colors = TopicColors()
    private var colorIndex: [String: Int] = [:]
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Cherry Flow")
    private let colorsFile = AppModel.support.appendingPathComponent("topic-colors.json")
    private let helperFile = AppModel.support.appendingPathComponent("conversations.json")
    private let watcherFile = AppModel.support.appendingPathComponent("notified.json")
    private let outboxFile = AppModel.support.appendingPathComponent("answers.json")

    init(sample: Bool) {
        self.sample = sample
        let standard = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("OpenBot/scripts/dispatcher").path
        folder = UserDefaults.standard.string(forKey: "dispatcherFolder") ?? standard
        if let data = try? Data(contentsOf: colorsFile), let saved = try? JSONDecoder().decode(TopicColors.self, from: data) { colors = saved }
    }

    func start() {
        guard !started else { return }
        started = true
        if sample {
            let s = SampleBoard.make(now: now)
            files = Source(value: s.dispatcher, lastGood: now); trello = Source(value: s.lists, lastGood: now); t3 = Source(value: s.t3, lastGood: now)
            comments = s.comments
            rebuild()
            return
        }
        // Answers that were on their way when the app quit. They are announced, never sent late.
        if let data = try? Data(contentsOf: outboxFile), let old = try? JSONDecoder().decode(Outbox.self, from: data) {
            for item in old.items { giveBack(item, afterQuitting(item)) }
        }
        saveOutbox()
        if let data = try? Data(contentsOf: helperFile), let saved = try? JSONDecoder().decode(HelperThreads.self, from: data) { helperThreads = saved }
        startWatching()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameVisible() }
        }
        Task {
            while !Task.isCancelled {
                await tick()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    // MARK: Reading

    private func tick() async {
        now = Date()
        if now.timeIntervalSince(lastTick) > 90 { awakeSince = now } // slept without telling us
        readFiles()
        followAnswers()
        if now >= nextTrello { await readTrello() }
        if now >= nextT3 { await readT3() }
        rebuild()
        if await readReviews() { rebuild() }
        endTalks()
        watch()
        lastTick = Date()
    }

    /// Someone is looking again, so the slow schedule no longer fits. A back-off after 429 stays.
    private func becameVisible() {
        if !schedule.backingOff { nextTrello = min(nextTrello, lastTrello.addingTimeInterval(60)) }
    }

    private func readFiles() {
        let base = URL(fileURLWithPath: folder)
        let state = base.appendingPathComponent("state.json"), events = base.appendingPathComponent("events.jsonl")
        let config = base.appendingPathComponent("config.json")
        let stamp = [state, events, config].map { url in
            let a = try? FileManager.default.attributesOfItem(atPath: url.path)
            return "\(a?[.modificationDate] as? Date ?? .distantPast) \(a?[.size] as? Int ?? 0)"
        }.joined(separator: "|")
        if stamp == filesStamp, files.problem == nil { files.lastGood = now; return }
        files = refreshed(files, at: now) {
            var data = try readDispatcherState(folder)
            guard let e = try? Data(contentsOf: events) else { throw Problem(description: "The dispatcher folder could not be read") }
            data.events = loadEvents(e)
            faults = loadFaults(e, since: now.addingTimeInterval(-3600))
            return data
        }
        let configNow = stamp.split(separator: "|").last.map(String.init)
        if configNow != configStamp { configStamp = configNow; access = nil } // the board or the Keychain item may have changed
        struct Served: Decodable { struct Repo: Decodable {}; var repos: [String: Repo] }
        repos = (try? Data(contentsOf: config)).flatMap { try? JSONDecoder().decode(Served.self, from: $0) }.map { Set($0.repos.keys) }
        helper = (try? Data(contentsOf: config)).flatMap(loadHelperSetup)
        filesStamp = stamp
    }

    private func trelloAccess() async throws -> (reader: TrelloReader, writer: TrelloWriter) {
        if let access { return access }
        struct Config: Decodable { struct K: Decodable { var service: String }; var boardId: String; var keychain: K }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")), let c = try? JSONDecoder().decode(Config.self, from: data) else {
            throw Problem(description: "config.json could not be read")
        }
        let key = try await Keychain.read(service: c.keychain.service, account: "trello-key")
        let token = try await Keychain.read(service: c.keychain.service, account: "trello-token")
        return (TrelloReader(boardID: c.boardId, key: key, token: token), TrelloWriter(key: key, token: token))
    }

    private func readTrello() async {
        var status = 0
        let from = folder, begun = Date()
        trelloBegun = begun
        do {
            let found = try await trelloAccess(), reader = found.reader
            guard folder == from else { return } // changed while we waited: the next tick starts over
            access = found
            let board = await Web.load(reader.board())
            guard folder == from else { return }
            status = board.status ?? 0
            if status == 401 { access = nil } // read the key and token again next time
            guard status == 200 else { throw Problem(description: board.status.map { "Trello answered with error \($0)" } ?? "Trello did not answer") }
            let lists = try decodeLists(board.data)
            trello = Source(value: lists, lastGood: now)
            sent = sent.filter { $0.value.pickedAt.map { $0 >= begun } ?? true } // the board now shows where those went
            status = await readComments(of: lists, with: reader)
            guard folder == from else { return }
            if !unread.isEmpty { trello.problem = unread.count == 1 ? "1 question could not be read" : "\(unread.count) questions could not be read" }
        } catch {
            guard folder == from else { return }
            trello = refreshed(trello, at: now) { throw error }
        }
        lastTrello = Date()
        nextTrello = lastTrello.addingTimeInterval(schedule.next(visible: windowVisible, lastStatus: status))
    }

    /// Only for cards that wait for the user, and only when something changed on them.
    private func readComments(of lists: [TrelloList], with reader: TrelloReader) async -> Int {
        let waiting = lists.filter { ListKind(listName: $0.name) == .needsYou }.flatMap(\.cards).filter { needsComments(card: $0, fetched: commentsSeen) }
        unread = Set(waiting.map(\.id))
        var worst = 200
        for card in waiting {
            let r = await Web.load(reader.comments(card: card.id))
            if r.status == 429 { return 429 }
            if r.status == 200, let found = try? decodeComments(r.data) {
                comments[card.id] = found; commentsSeen[card.id] = card.lastActivity; unread.remove(card.id)
            } else { worst = r.status == 200 ? worst : r.status ?? 0 }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return worst
    }

    private func readT3() async {
        nextT3 = now.addingTimeInterval(30)
        if t3Token == nil { t3Token = try? await Keychain.read(service: "cherry-flow", account: "t3-token") }
        guard let token = t3Token else { t3.problem = "Connect T3 in Settings to see stuck tasks"; return }
        guard let runtime = T3.runtime(), let base = try? t3BaseURL(runtimeJSON: runtime) else { t3 = Source(lastGood: t3.lastGood, problem: t3Problem(status: nil)); return }
        let r = await Web.load(t3ShellRequest(base: base, token: token))
        // Old activity would make every running task look stuck, so a failed read clears it.
        if r.status == 401 || r.status == 403 { t3Token = nil } // it may have been replaced in the Keychain
        if let problem = t3Problem(status: r.status) { t3 = Source(lastGood: t3.lastGood, problem: problem); return }
        do { t3 = Source(value: try decodeShell(r.data), lastGood: now) }
        catch T3SelfTest.missing(let field) { t3 = Source(lastGood: t3.lastGood, problem: "This T3 version is not supported yet (no \(field))") }
        catch { t3 = Source(lastGood: t3.lastGood, problem: "This T3 version is not supported yet") }
    }

    /// The card shows only the start of a review. The rest is in the reviewer's thread. True if something new was found.
    private func readReviews() async -> Bool {
        guard t3.value != nil, let token = t3Token, let runtime = T3.runtime(), let base = try? t3BaseURL(runtimeJSON: runtime) else { return false }
        let wanted = Set(snapshot.decisions.filter { $0.kind == .reviewFailed }.compactMap { $0.card.flatMap { files.value?.cards[$0.id]?.verifier } })
        verdicts = verdicts.filter { wanted.contains($0.key) }
        verdictsTried = verdictsTried.filter { wanted.contains($0.key) }
        var found = false
        for thread in wanted where verdicts[thread] == nil && now.timeIntervalSince(verdictsTried[thread] ?? .distantPast) > 120 {
            verdictsTried[thread] = now
            let r = await Web.load(t3ThreadRequest(base: base, token: token, thread: thread))
            guard r.status == 200 else { continue }
            let data = r.data // a whole thread can be large, so it is not read on the main thread
            if let text = await Task.detached(operation: { decodeFailedVerdict(data) }).value { verdicts[thread] = text; found = true }
        }
        return found
    }

    func connectT3() async {
        do {
            let token = try await T3.issueToken()
            try await Keychain.save(service: "cherry-flow", account: "t3-token", secret: token)
            t3Token = token
            now = Date()
            await readT3()
            rebuild()
        } catch { t3.problem = "\(error)" }
    }

    private var windowVisible: Bool { NSApp.windows.contains { $0.canBecomeMain && $0.isVisible && $0.occlusionState.contains(.visible) } }

    // MARK: Meaning

    private func rebuild() {
        let data = files.value ?? DispatcherData()
        let next = buildSnapshot(trello: trello.value ?? [], dispatcher: data, t3: t3.value, comments: comments, unread: unread, repos: repos, now: now)
        var index: [String: Int] = [:]
        let before = colors
        for (project, tasks) in Dictionary(grouping: next.tasks, by: \.project) { colors.release(project: project, live: Set(tasks.compactMap(\.topic))) }
        for t in next.tasks { if let topic = t.topic { index[t.project + "\n" + topic] = colors.color(project: t.project, topic: topic) } }
        if colors != before, !sample { saveColors() }
        var times: [String: CycleTime] = [:]
        times[""] = cycleTime(data.events, only: nil, now: now)
        for p in next.projects { times[p] = cycleTime(data.events, only: next.links(project: p), now: now) }
        var failed: [String: FailedReview] = [:]
        for d in next.decisions where d.kind == .reviewFailed {
            if let id = d.card?.id, let ask = d.ask { failed[id] = failedReview(ask: ask, comments: comments[id] ?? [], full: data.cards[id]?.verifier.flatMap { verdicts[$0] }) }
        }
        if failed != reviews { reviews = failed }
        colorIndex = index
        cycles = times
        snapshot = next
        loaded = trello.value != nil
        if let t = topic, !next.tasks.contains(where: { $0.topic == t && ListKind.columns.contains($0.list) && (project == nil || $0.project == project) }) { topic = nil }
    }

    private func saveColors() {
        try? FileManager.default.createDirectory(at: colorsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(colors).write(to: colorsFile, options: .atomic)
    }

    func topicColor(_ project: String, _ topic: String) -> Int { colorIndex[project + "\n" + topic] ?? 0 }
    var cycle: CycleTime? { cycles[project ?? ""] }
    /// What still needs an answer, in every project.
    var allDecisions: [Decision] { snapshot.decisions.filter { d in !(d.card.map { answered($0.id) && !settling.contains($0.id) } ?? false) } }
    var decisions: [Decision] { allDecisions.filter { project == nil || $0.card?.project == project } }
    var decisionGroups: [DecisionGroup] { groups(decisions) }
    /// An answer for this card is on its way, or with the dispatcher.
    func answered(_ card: String) -> Bool { sent[card] != nil || outbox.items.contains { $0.id == card } }
    var currentDecision: Decision? { decisions.first { $0.card?.id == pickedDecision } ?? decisions.first }
    func task(_ id: String?) -> TaskItem? { snapshot.tasks.first { $0.id == id } }

    /// One line per source that is missing or out of date.
    var problems: [String] {
        func line(_ name: String, _ problem: String?, _ good: Date?) -> String? {
            problem.map { p in good.map { "\(name): \(p). Last read \($0.formatted(date: .omitted, time: .shortened))" } ?? "\(name): \(p)" }
        }
        return warnings + [line("Dispatcher", files.problem, files.lastGood), line("Trello", trello.problem, trello.lastGood), line("T3", t3.problem, t3.lastGood)].compactMap { $0 }
    }

    // MARK: Asking the helper

    private func repo(of decision: Decision) -> String? {
        guard let card = decision.card else { return nil }
        return card.repo ?? trelloCard(card.id).flatMap { repoLine($0.desc) }
    }
    private func trelloCard(_ id: String) -> TrelloCard? { trello.value?.lazy.flatMap(\.cards).first { $0.id == id } }

    func canAsk(_ decision: Decision) -> Bool { decision.ask != nil && (sample || repo(of: decision).map { helper?.repos[$0] != nil } == true) }

    /// Starts or continues the conversation about this decision. It never touches the card or the builder.
    func askHelper(_ question: String, about decision: Decision) {
        let key = choiceKey(decision), before = talks[key] ?? HelperTalk()
        guard canAsk(decision), !before.working else { return }
        talkDrafts[key] = nil
        talks[key] = HelperTalk(turns: before.turns + [.init(question: question)], working: true)
        Task {
            if sample {
                try? await Task.sleep(for: .seconds(1.5))
                talks[key] = HelperTalk(turns: before.turns + [.init(question: question, answer: "This is the sample board, so no agent was started. On your own board a helper reads the card, the code and the pull request, and answers here.")])
                return
            }
            do {
                guard let helper, let card = decision.card, let ask = decision.ask, let repo = repo(of: decision) else { throw Problem(description: "The dispatcher folder could not be read") }
                guard let node = Node.find(dispatcher: folder) else { throw Problem(description: "The node command was not found") }
                if let thread = helperThreads.thread(decision) {
                    _ = try await node.run(prompt: helperFollowUp(question)) { helperSend(helper, thread: thread, promptFile: $0) }
                } else {
                    let context = HelperContext(title: card.title, link: card.shortLink, desc: trelloCard(card.id)?.desc ?? "", ask: ask.text, repo: repo, folder: helper.repos[repo]?.folder, pr: card.pr,
                                                comments: comments[card.id] ?? [], review: files.value?.cards[card.id]?.verifier.flatMap { verdicts[$0] })
                    let said = try await node.run(prompt: helperPrompt(context, question: question)) { helperStart(helper, repo: repo, link: card.shortLink, promptFile: $0) ?? [] }
                    guard let thread = startedThread(said) else { throw Problem(description: "T3 did not name the new thread") }
                    helperThreads.set(decision, thread: thread)
                    saveTalks()
                }
                await followTalk(decision, atLeast: before.turns.count + 1)
            } catch {
                // It may have started after all. Asking again is the user's choice.
                talks[key] = HelperTalk(turns: before.turns, problem: "The question could not be sent: \(error)")
                talkDrafts[key] = question
            }
        }
    }

    /// For a conversation from before a restart.
    func openTalk(_ decision: Decision) async {
        if !sample, talks[choiceKey(decision)] == nil, helperThreads.thread(decision) != nil { await followTalk(decision, atLeast: 1) }
    }

    /// Reads the thread every few seconds until the helper is done.
    private func followTalk(_ decision: Decision, atLeast turns: Int) async {
        let key = choiceKey(decision)
        guard let thread = helperThreads.thread(decision), following.insert(thread).inserted else { return }
        defer { following.remove(thread) }
        var misses = 0
        let begun = Date()
        while helperThreads.thread(decision) == thread {
            if t3Token == nil { t3Token = try? await Keychain.read(service: "cherry-flow", account: "t3-token") }
            var problem = t3Token == nil ? "Connect T3 in Settings to see the answer" : "T3 is not running"
            if let token = t3Token, let runtime = T3.runtime(), let base = try? t3BaseURL(runtimeJSON: runtime) {
                let r = await Web.load(t3ThreadRequest(base: base, token: token, thread: thread)), data = r.data
                if let p = t3Problem(status: r.status) { problem = p }
                else if let talk = await Task.detached(operation: { decodeTalk(data) }).value {
                    // A question that was just sent may not be in the thread yet.
                    let early = !talk.working && talk.turns.last?.answer == nil && Date().timeIntervalSince(begun) < 30 // the run may not be listed yet
                    if talk.turns.count < turns { misses += 1; problem = "The question is not in the thread yet" }
                    else if !early { misses = 0; talks[key] = talk; if !talk.working { return } }
                    if misses < 10 { try? await Task.sleep(for: .seconds(3)); continue }
                } else { problem = "This T3 version is not supported yet" }
            }
            misses += 1
            if misses >= 10 { talks[key] = HelperTalk(turns: talks[key]?.turns ?? [], problem: "The answer could not be read. \(problem).") ; return }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// Once a decision is gone, its thread is marked as done in T3.
    private func endTalks() {
        guard !sample, trello.value != nil, trello.problem == nil else { return }
        let ended = helperThreads.ended(snapshot.decisions)
        guard !ended.isEmpty else { return }
        saveTalks()
        let open = Set(snapshot.decisions.map(choiceKey))
        talks = talks.filter { open.contains($0.key) }
        guard let helper, let node = Node.find(dispatcher: folder) else { return }
        Task { for thread in ended { _ = try? await node.run([helper.t3ctl, "settle", "--thread", thread]) } }
    }

    private func saveTalks() { try? JSONEncoder().encode(helperThreads).write(to: helperFile, options: .atomic) }

    // MARK: Notifications

    private func startWatching() {
        // Without this macOS slows down an app without a window, and the checks come late.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching the dispatcher")
        if let data = try? Data(contentsOf: watcherFile), let saved = try? JSONDecoder().decode(Watcher.self, from: data) { watcher = saved }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.awakeSince = Date() }
        }
        let n = Notifier()
        n.clicked = { [weak self] kind, card in self?.show(kind, card) }
        n.failed = { [weak self] in self?.notificationProblem = $0 }
        n.start()
        notifier = n
        // Once. If the user switches it off later, it stays off.
        if !UserDefaults.standard.bool(forKey: "loginItemSet") {
            UserDefaults.standard.set(true, forKey: "loginItemSet")
            try? SMAppService.mainApp.register()
        }
    }

    private func watch() {
        guard let notifier else { return }
        let before = watcher, at = Date(), base = URL(fileURLWithPath: folder)
        if at >= nextDisk {
            nextDisk = at.addingTimeInterval(60)
            freeBytes = (try? base.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
        }
        let saved = try? FileManager.default.attributesOfItem(atPath: base.appendingPathComponent("state.json").path)[.modificationDate] as? Date
        let found = watcher.look(Sighting(
            now: at, awakeSince: awakeSince, dispatcher: files.problem == nil ? files.value : nil, stateSaved: saved, faults: faults, freeBytes: freeBytes,
            board: trello.value == nil ? nil : snapshot, t3Settled: t3.value != nil || t3.problem != nil, answered: Set(sent.keys).union(outbox.items.map(\.id))))
        notifier.remove(found.remove)
        for alert in found.show { notifier.show(alert) }
        if let newest = watcher.newestWaiting, newest > trelloBegun { hurryTrello() } // its text is on the board by now
        let wrong = [watcher.dispatcherProblem.map { "Dispatcher: \($0)" }, watcher.diskProblem.map { "Disk: \($0)" }].compactMap { $0 }
        if wrong != warnings { warnings = wrong }
        if watcher != before { try? JSONEncoder().encode(watcher).write(to: watcherFile, options: .atomic) }
    }

    private func show(_ kind: CherryCore.Alert.Kind, _ card: String?) {
        project = nil
        openTask = nil
        switch kind {
        case .decision: pickedGroup = nil; pickedDecision = card; screen = .decisions
        case .stuck: topic = nil; openTask = card; screen = .board
        case .dispatcher, .disk: screen = .overview
        }
        showWindow()
    }

    func showWindow() {
        NSApp.setActivationPolicy(.regular) // after a start at login there is no Dock icon
        openMain()
        NSApp.activate()
    }

    func testNotification() { notifier?.show(CherryCore.Alert(id: "test", kind: .dispatcher, title: "Notifications work", body: "Cherry Flow will tell you when something needs you.")) }
    func checkNotifications() async { if let notifier { notificationProblem = await notifier.problem() } }

    // MARK: Answering

    func choose(_ option: DecisionOption, for decision: Decision) {
        guard let card = decision.card else { return }
        switch option.action {
        case .copyAndOpen(let text): answer(text, typed: false, to: decision)
        case .openPR(let url): open(url)
        case .openCard: open(card.url)
        }
    }

    /// A card that fails again has other findings, so its earlier ticks mean nothing.
    func choiceKey(_ decision: Decision) -> String { "\(decision.card?.id ?? "")@\(decision.ask?.at.timeIntervalSince1970 ?? 0)" }

    /// Starts the 5 seconds. Nothing leaves this Mac before they are over.
    func answer(_ text: String, typed: Bool, to decision: Decision) {
        guard let card = decision.card, let ask = decision.ask, case .yes(let window) = decision.answer, !answered(card.id) else { return }
        if let problem = answerProblem(text, window) { say(problem); return }
        guard outbox.add(card: card.id, title: card.title, text: text, typed: typed, ask: ask, now: Date()) else { return }
        if typed { drafts[card.id] = nil }
        settling.insert(card.id)
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            settle(card.id)
            while let item = outbox.items.first(where: { $0.id == card.id }), !item.sending {
                let left = item.sendAt.timeIntervalSinceNow
                if left > 0 { try? await Task.sleep(for: .seconds(left)); continue }
                if let due = outbox.begin(card.id, now: Date()) { await post(due) }
            }
        }
    }

    /// Brings in the next decision, unless the user already moved on.
    private func settle(_ id: String) {
        guard settling.contains(id) else { return }
        let before = decisions, current = currentDecision?.card?.id
        settling.remove(id)
        forward = true
        if current == id, let i = before.firstIndex(where: { $0.card?.id == id }) { pickedDecision = i + 1 < before.count ? before[i + 1].card?.id : nil }
    }

    func undo(_ id: String) {
        guard let item = outbox.undo(id) else { return }
        settling.remove(id)
        if item.typed { drafts[id] = item.text }
        forward = false
        pickedGroup = nil
        pickedDecision = id
    }

    /// The same answer for several cards. One 5 seconds, one undo, then one card after the other.
    func answerTogether(_ group: DecisionGroup, only cards: Set<String>) {
        let chosen = group.decisions.filter { d in d.card.map { cards.contains($0.id) && !answered($0.id) } ?? false }
        let id = UUID().uuidString
        let added = outbox.addTogether(chosen.compactMap { d in d.card.flatMap { c in d.ask.map { (card: c.id, title: c.title, ask: $0) } } }, text: group.reply, group: id, now: Date())
        guard !added.isEmpty else { return }
        forward = true
        pickedGroup = nil
        Task {
            while let next = outbox.items.first(where: { $0.group == id })?.sendAt.timeIntervalSinceNow, next > 0 { try? await Task.sleep(for: .seconds(next)) }
            let result = await sendTogether(added, pause: { try? await Task.sleep(for: .seconds(1.5)) }, send: { card in
                guard let due = self.outbox.begin(card, now: Date()) else { return nil }
                return await self.post(due)
            })
            for item in outbox.undoTogether(id) { giveBack(item, "This answer was not sent. \(trelloBusy)") }
            if !result.sent.isEmpty, !sample { say(result.sent.count == added.count ? "Sent to all \(added.count) tasks." : "Sent to \(result.sent.count) of \(added.count) tasks.") }
        }
    }

    /// Between two cards none is being sent, so the time decides.
    func outboxStarted(_ group: String) -> Bool { outbox.items.contains { $0.group == group && ($0.sending || $0.sendAt <= Date()) } }

    /// Takes back every answer of a group that is not being sent yet.
    func undoTogether(_ group: String) {
        let back = outbox.undoTogether(group)
        guard let first = back.first else { return }
        forward = false
        pickedGroup = decisionGroups.contains { $0.id == first.text } ? first.text : nil
    }

    func dismiss(_ trouble: AnswerTrouble) { troubles.removeAll { $0.id == trouble.id } }

    /// The one place that writes to Trello.
    @discardableResult
    private func post(_ item: PendingAnswer) async -> SendResult {
        if sample { // it has no Trello access, so there is nothing to send with
            sent[item.id] = SentAnswer(window: AnswerWindow(askAt: now), title: item.title, at: now)
            outbox.finish(item.id)
            say("Sample board: nothing was sent")
            return .notSent("")
        }
        let from = folder
        let result = await send(item, from: from)
        switch result {
        case .sent(let window):
            if folder == from {
                sent[item.id] = SentAnswer(window: window, title: item.title, at: Date())
                comments[item.id, default: []].append(TrelloComment(at: Date(), text: item.text))
            }
            say("Answer sent. The dispatcher reads it within a minute.")
        case .notSent(let why): giveBack(item, "This answer was not sent. \(why)")
        case .unsure(let why): giveBack(item, why)
        }
        outbox.finish(item.id)
        if case .sent = result { return result }
        commentsSeen[item.id] = nil // read the question again
        if result != .notSent(trelloBusy) { hurryTrello() }
        return result
    }

    private func send(_ item: PendingAnswer, from folder: String) async -> SendResult {
        do {
            let t = try await trelloAccess()
            guard self.folder == folder else { return .notSent("The dispatcher folder was changed.") }
            return await AnswerSender(reader: t.reader, writer: t.writer, dispatcher: { try? readDispatcherState(folder) }, web: { await Web.load($0) }, pause: { try? await Task.sleep(for: .seconds($0)) }).send(item)
        } catch { return .notSent("\(error).") }
    }

    /// Tells the user, and puts a typed text back in its box.
    private func giveBack(_ item: PendingAnswer, _ message: String) {
        if item.typed { drafts[item.id] = item.text }
        troubles.append(AnswerTrouble(title: item.title, message: message, card: item.id))
    }

    /// Runs right after the dispatcher's files were read.
    private func followAnswers() {
        guard files.problem == nil, let data = files.value else { return }
        for (id, s) in sent where s.pickedAt == nil {
            var message: String?
            switch outcome(card: id, sent: s.window, dispatcher: data) {
            case .waiting: if now.timeIntervalSince(s.at) > 180 { message = "Your answer is on the card, but the dispatcher has not read it for 3 minutes. Check that it is running." }
            case .pickedUp: sent[id]?.pickedAt = Date(); hurryTrello(); say("The dispatcher got your answer.")
            case .lost: message = "The dispatcher read your answer but could not pass it on. Check the task in T3, then answer again."
            case .stopped: message = "The dispatcher stopped this task before reading your answer."
            }
            if let message {
                sent[id] = nil
                troubles.append(AnswerTrouble(title: s.title, message: message, card: id))
            }
        }
    }

    private func hurryTrello() { if !schedule.backingOff { nextTrello = .distantPast } }

    private func saveOutbox() {
        guard !sample else { return }
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(outbox).write(to: outboxFile, options: .atomic)
    }

    // MARK: Opening pages

    func open(_ url: URL) { if !sample { NSWorkspace.shared.open(url) } else { say("Sample board: this would open \(url.host ?? "a page")") } }

    private func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled { notice = nil } }
    }
}
