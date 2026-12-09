import AppKit
import CherryCore
import Observation
import ServiceManagement

enum Screen: String, CaseIterable, Identifiable {
    case overview = "Overview", decisions = "Decisions", board = "Board", deliverables = "Deliverables", backlog = "Backlog", discarded = "Discarded"
    var id: String { rawValue }
}

/// An answer that is on the card and that the dispatcher has not acted on yet, as far as we know.

/// Something about an answer the user has to know. It stays until dismissed.
struct AnswerTrouble: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var card: String // Trello id
}

/// Reads the three sources on a schedule and turns them into one snapshot.
/// On Trello the only thing it can change is adding the user's answer as a comment (`post`).
/// On Cherry Flow's own store (after the cutover) it can also move cards by hand, create tasks and comment freely, through CherryAgent only.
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
    private var sent: [String: FollowedAnswer] = [:] { didSet { saveFollowing() } } // by card id, kept in following.json
    private(set) var warnings: [String] = [] // what the watcher says is wrong now
    private(set) var notificationProblem: String?
    private var settling: Set<String> = [] // just answered, and still on screen while the choice lights up

    var screen = Screen.overview
    var project: String?
    var topic: String?
    var openTask: String?
    var pickedDecision: String?
    var pickedDeliverable: String?
    private(set) var book = DeliverableBook()
    private(set) var boardCards: [FeatureCard] = []
    private(set) var jobProblems: [String: String] = [:] // what a helper could not do, by deliverable
    private(set) var starting: Set<String> = [] // deliverables whose helper is being started
    var pickedGroup: String? // shown instead of a decision: a group's reply, or `AppModel.noChecks`
    static let noChecks = "\u{0}no checks"
    var forward = true // which side the next decision comes from
    private(set) var talks: [String: HelperTalk] = [:] // questions to the helper, by card and question, see `choiceKey`
    var talkDrafts: [String: String] = [:]
    var drafts: [String: String] = [:] // typed answers by card id
    private(set) var reviews: [String: FailedReview] = [:] // by card id
    var leftOut: [String: Set<Int>] = [:] // findings the user does not want fixed, by card and question, see `choiceKey`
    var rest: [String: FailedReview.Rest] = [:]
    /// Where the cards live, from the dispatcher's config.json. Moving, new tasks and free comments exist only on Cherry Flow.
    private(set) var store = CardStore.trello
    var onCherry: Bool { if case .cherry = store { true } else { sample } }
    var storeName: String { if case .cherry = store { "Cherry Flow" } else { "Trello" } }
    private(set) var details: [String: CardDetails] = [:] // the card's text and latest comments, for the card panel
    var commentDrafts: [String: String] = [:]
    private(set) var busyCards: Set<String> = [] // a move or comment is on its way
    var newTaskOpen = false
    private(set) var taskDraft = TaskDraftState()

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
    @ObservationIgnored private var bookBoard: String? // nil while the file of this board was not read
    @ObservationIgnored private var triedBoard: String?
    @ObservationIgnored private var trelloBoard: String?
    @ObservationIgnored private var lists: [ListKind: String] = [:] // list ids on Cherry Flow, from the last board read
    @ObservationIgnored private var bookSaveFailed = false
    @ObservationIgnored private var followedJobs: Set<String> = []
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
    private let followingFile = AppModel.support.appendingPathComponent("following.json")
    private var outboxSaveFailed = false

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
            book = SampleBoard.book(lists: s.lists, dispatcher: s.dispatcher, now: now)
            rebuild()
            boardCards = featureCards(s.lists, dispatcher: s.dispatcher, features: book.features)
            return
        }
        // Answers that were on their way when the app quit. They are announced, never sent late.
        if let data = try? Data(contentsOf: outboxFile), let old = try? JSONDecoder().decode(Outbox.self, from: data) {
            for item in old.items { giveBack(item, afterQuitting(item)) }
        }
        saveOutbox()
        // Answers on a card that the dispatcher had not picked up yet. A day later they are not followed any more.
        if let data = try? Data(contentsOf: followingFile), let old = try? JSONDecoder().decode([FollowedAnswer].self, from: data) {
            sent = Dictionary(old.filter { !$0.finished && Date().timeIntervalSince($0.at) < 86_400 }.map { ($0.card, $0) }, uniquingKeysWith: { a, _ in a })
        }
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
        followDeliverables()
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
        let nextStore = (try? Data(contentsOf: config)).map(cardStore) ?? .trello
        if nextStore != store {
            store = nextStore; Web.store = nextStore; access = nil; lists = [:]; details = [:]
            commentsSeen = [:] // the cards have new ids, so read their questions again
            hurryTrello()
        }
        struct Served: Decodable { struct Repo: Decodable {}; var repos: [String: Repo] }
        repos = (try? Data(contentsOf: config)).flatMap { try? JSONDecoder().decode(Served.self, from: $0) }.map { Set($0.repos.keys) }
        helper = (try? Data(contentsOf: config)).flatMap(loadHelperSetup)
        struct Board: Decodable { var boardId: String }
        if let id = (try? Data(contentsOf: config)).flatMap({ try? JSONDecoder().decode(Board.self, from: $0) })?.boardId, id != triedBoard { triedBoard = id; openBook(id) }
        filesStamp = stamp
    }

    private func trelloAccess() async throws -> (reader: TrelloReader, writer: TrelloWriter) {
        if let access { return access }
        struct Config: Decodable { struct K: Decodable { var service: String }; var boardId: String; var keychain: K }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")), let c = try? JSONDecoder().decode(Config.self, from: data) else {
            throw Problem(description: "config.json could not be read")
        }
        // On Cherry Flow the requests go to CherryAgent's socket without the Trello key, which is not needed or read.
        if case .cherry = store { return (TrelloReader(boardID: c.boardId, key: "", token: ""), TrelloWriter(key: "", token: "")) }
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
            guard status == 200 else { throw Problem(description: board.status.map { "\(storeName) answered with error \($0)" } ?? "\(storeName) did not answer") }
            let lists = try decodeLists(board.data)
            if case .cherry = store { self.lists = listIDs(board.data) }
            trello = Source(value: lists, lastGood: now)
            trelloBoard = reader.boardID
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
        let next = buildSnapshot(trello: trello.value ?? [], dispatcher: data, t3: t3.value, comments: comments, unread: unread, repos: repos, features: book.features, now: now)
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
        return warnings + [line("Dispatcher", files.problem, files.lastGood), line(storeName, trello.problem, trello.lastGood), line("T3", t3.problem, t3.lastGood)].compactMap { $0 }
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

    // MARK: Deliverables

    private func bookFile(_ board: String) -> URL { AppModel.support.appendingPathComponent("deliverables-\(board.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }).json") }

    /// Each board has its own file. One that can't be understood is put aside, because it holds what the user wrote.
    private func openBook(_ board: String) {
        book = DeliverableBook(); bookBoard = nil; boardCards = []; jobProblems = [:]; followedJobs = []
        let file = bookFile(board), files = FileManager.default
        if files.fileExists(atPath: file.path) {
            do {
                let data = try Data(contentsOf: file)
                if let saved = try? JSONDecoder().decode(DeliverableBook.self, from: data) { book = saved } else {
                    let aside = file.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
                    try files.moveItem(at: file, to: aside)
                    troubles.append(AnswerTrouble(title: "Deliverables", message: "The saved deliverables could not be understood. The file was kept as \(aside.lastPathComponent).", card: ""))
                }
            } catch {
                troubles.append(AnswerTrouble(title: "Deliverables", message: "The saved deliverables could not be opened, so changes to them are not kept: \(error.localizedDescription)", card: ""))
                return
            }
        }
        bookBoard = board
    }

    /// Changes to the book go through here, so that none is forgotten on disk.
    private func edit(_ change: (inout DeliverableBook) -> Void) {
        var next = book
        change(&next)
        guard next != book else { return }
        book = next
        guard !sample, let board = bookBoard else { return }
        do {
            try FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: bookFile(board), options: .atomic)
            bookSaveFailed = false
        } catch {
            if !bookSaveFailed { troubles.append(AnswerTrouble(title: "Deliverables", message: "Your changes could not be saved: \(error.localizedDescription)", card: "")) }
            bookSaveFailed = true
        }
    }

    /// The board, the dispatcher's files and the saved deliverables are all read, and belong together.
    var canEditDeliverables: Bool { trello.value != nil && files.value != nil && (sample || (files.problem == nil && bookBoard != nil && trelloBoard == bookBoard)) }

    /// The board as deliverables see it, or nil if it can't be trusted right now.
    private var trustedBoard: [FeatureCard]? {
        guard canEditDeliverables, let lists = trello.value, let data = files.value else { return nil }
        return featureCards(lists, dispatcher: data, repos: repos, features: book.features)
    }

    private func followDeliverables() {
        guard let cards = trustedBoard, let data = files.value else { return }
        if cards != boardCards { boardCards = cards }
        var ready: [Deliverable] = []
        edit { ready = $0.look(cards, dispatcher: data) }
        for d in ready { notifier?.show(CherryCore.Alert(id: "deliverable-\(d.id)", kind: .deliverable, title: "\(d.name) is ready to try", body: d.promise.isEmpty ? "\(d.project), \(d.feature)" : d.promise, card: d.id)) }
        for d in book.deliverables {
            if let job = d.job { follow(job, of: d.id) }
            else if d.status == .ready, !d.finishTried, d.url == nil || d.steps.isEmpty { askToFinish(d.id) }
        }
    }

    var deliverables: [Deliverable] {
        let order: [DeliverableStatus] = [.ready, .waitingForYou, .rollingOut, .inProgress, .planned, .accepted]
        return book.deliverables.filter { project == nil || $0.project == project }.enumerated()
            .sorted { (order.firstIndex(of: $0.element.status) ?? 0, $0.offset) < (order.firstIndex(of: $1.element.status) ?? 0, $1.offset) }.map(\.element)
    }
    var readyDeliverables: [Deliverable] { deliverables.filter { $0.status == .ready } }

    /// False if the feature already has another one, or the board can't be read.
    func save(_ d: Deliverable) -> Bool {
        guard let cards = trustedBoard, let data = files.value else { return false }
        var d = d, saved = false
        if let now = book.deliverables.first(where: { $0.id == d.id }) { // the form only changes these; the rest may have moved on meanwhile
            var kept = now
            kept.project = d.project; kept.feature = d.feature; kept.name = d.name; kept.promise = d.promise; kept.steps = d.steps; kept.link = d.link; kept.rollout = d.rollout; kept.suggested = d.suggested
            d = kept
        }
        edit { saved = $0.save(d, board: cards, dispatcher: data) }
        if saved { pickedDeliverable = d.id }
        return saved
    }
    func removeDeliverable(_ id: String) { edit { $0.remove(id) }; notifier?.remove(["deliverable-\(id)"]) }
    func accept(_ id: String) { edit { $0.accept(id, now: Date()) }; notifier?.remove(["deliverable-\(id)"]) }
    func reopen(_ id: String) { edit { $0.reopen(id) }; followDeliverables() }
    func confirmSuggestions(_ id: String) { edit { $0.change(id) { $0.suggested = [] } } }
    func complain(_ id: String, _ text: String) {
        var saved = false
        edit { saved = $0.complain(id, text) }
        guard saved else {
            copy(text)
            say("Not saved: a card joined this feature, so it is not ready any more. Your text is on the clipboard.")
            return
        }
        notifier?.remove(["deliverable-\(id)"])
        askForFix(id)
    }

    /// Nil goes back to what Trello says. Trello itself is not changed.
    func setFeature(_ feature: String?, of card: String) {
        guard sample || bookBoard != nil else { say("The board has not been read yet"); return }
        edit { $0.setFeature(feature, card: card) }
        rebuild()
        followDeliverables()
    }
    func hasOwnFeature(_ card: String) -> Bool { book.features[card] != nil }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        say("Copied")
    }

    // MARK: Helpers for deliverables

    private func helperCards(_ project: String, _ feature: String) -> [HelperCard] {
        let wanted = Set(boardCards.of(project: project, feature: feature).map(\.id))
        return (trello.value ?? []).flatMap { l in l.cards.filter { wanted.contains($0.id) }.map { HelperCard(id: $0.id, shortLink: $0.shortLink, title: $0.name, list: l.name, desc: $0.desc) } }
    }

    /// The text for a new one, from the feature's cards.
    func suggestDeliverable(project: String, feature: String) async throws -> DeliverableSuggestion {
        let cards = helperCards(project, feature)
        guard !cards.isEmpty else { throw Problem(description: "No card has this feature yet") }
        if sample { try? await Task.sleep(for: .seconds(1.5)); return DeliverableSuggestion(name: feature, promise: "This is the sample board, so no agent was started.", steps: "1. On your own board a helper writes the steps.", link: "https://example.com", rollout: cards.first?.id) }
        let thread = try await startHelper(draftPrompt(project: project, feature: feature, cards: cards), cards: cards, title: feature)
        defer { settleHelper(thread) }
        let found = parseSuggestion(try await answer(in: thread), cards: cards)
        guard found != DeliverableSuggestion() else { throw Problem(description: "The helper found nothing to suggest") }
        return found
    }

    /// Completes the link and the steps of one that is ready.
    func askToFinish(_ id: String) {
        edit { $0.change(id) { $0.finishTried = true } } // before it starts, so that a failure does not start another
        guard let d = book.deliverables.first(where: { $0.id == id }) else { return }
        let cards = helperCards(d.project, d.feature)
        startJob(.finish, d, cards) {
            var said: [TrelloComment] = []
            if let card = d.rollout, let reader = try? await self.trelloAccess().reader {
                let r = await Web.load(reader.comments(card: card))
                if r.status == 200 { said = (try? decodeComments(r.data)) ?? [] }
            }
            return finishPrompt(d, cards: cards, comments: said)
        }
    }

    /// Writes the card that fixes what the user reported.
    func askForFix(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }), let problem = d.complaint?.text else { return }
        let cards = helperCards(d.project, d.feature)
        startJob(.fix, d, cards) { fixPrompt(d, problem: problem, cards: cards) }
    }

    private func startJob(_ kind: Deliverable.Job.Kind, _ d: Deliverable, _ cards: [HelperCard], _ prompt: @escaping () async -> String) {
        guard !starting.contains(d.id), d.job == nil else { return }
        starting.insert(d.id)
        jobProblems[d.id] = nil
        Task {
            defer { starting.remove(d.id) }
            if sample {
                try? await Task.sleep(for: .seconds(1.5))
                finishJob(kind, of: d.id, kind == .fix ? "CARD:\n[\(d.project)] \(d.feature) Fix it\n\nThis is the sample board, so no agent was started." : "LINK: https://example.com\nSTEPS:\n1. Open it")
                return
            }
            do {
                let thread = try await startHelper(await prompt(), cards: cards, title: d.feature)
                edit { $0.change(d.id) { $0.job = .init(kind: kind, thread: thread) } }
                follow(.init(kind: kind, thread: thread), of: d.id)
            } catch { jobProblems[d.id] = "The helper could not be started: \(error)" }
        }
    }

    /// Also picks up a helper that was at work when the app quit.
    private func follow(_ job: Deliverable.Job, of id: String) {
        guard !sample, followedJobs.insert(job.thread).inserted else { return }
        let board = bookBoard
        Task {
            do {
                let text = try await answer(in: job.thread)
                if board == bookBoard { finishJob(job.kind, of: id, text) }
            } catch { if board == bookBoard { edit { $0.change(id) { $0.job = nil } }; jobProblems[id] = "\(error)" } }
            settleHelper(job.thread)
        }
    }

    private func finishJob(_ kind: Deliverable.Job.Kind, of id: String, _ text: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }) else { return }
        let found = parseSuggestion(text, cards: []), fix = parseFixCard(text)
        edit { $0.change(id) { d in
            d.job = nil
            switch kind {
            case .finish: d.complete(found)
            case .fix: d.complaint?.fix = fix
            }
        } }
        if kind == .fix ? fix == nil && d.complaint != nil : found == DeliverableSuggestion() { jobProblems[id] = kind == .fix ? "The helper did not write a card." : "The helper found no link and no steps." }
    }

    private func startHelper(_ prompt: String, cards: [HelperCard], title: String) async throws -> String {
        guard let helper else { throw Problem(description: "The dispatcher's settings could not be read") }
        guard let repo = cards.lazy.compactMap({ repoLine($0.desc) }).first(where: { helper.repos[$0] != nil }) else { throw Problem(description: "None of its cards names a repo the dispatcher knows") }
        guard let node = Node.find(dispatcher: folder) else { throw Problem(description: "The node command was not found") }
        let said = try await node.run(prompt: prompt) { helperStart(helper, repo: repo, link: title, promptFile: $0) ?? [] }
        guard let thread = startedThread(said) else { throw Problem(description: "T3 did not name the new thread") }
        return thread
    }

    /// Waits for the helper. Gives up after half an hour, or when T3 can't be read for five minutes.
    private func answer(in thread: String) async throws -> String {
        let begun = Date()
        var lastRead = Date()
        while Date().timeIntervalSince(begun) < 1800 {
            if t3Token == nil { t3Token = try? await Keychain.read(service: "cherry-flow", account: "t3-token") }
            if let token = t3Token, let runtime = T3.runtime(), let base = try? t3BaseURL(runtimeJSON: runtime) {
                let r = await Web.load(t3ThreadRequest(base: base, token: token, thread: thread)), data = r.data
                if r.status == 200, let talk = await Task.detached(operation: { decodeTalk(data) }).value {
                    lastRead = Date()
                    if !talk.working {
                        if let answer = talk.turns.last?.answer { return answer }
                        if Date().timeIntervalSince(begun) > 30 { throw Problem(description: talk.problem ?? "The helper gave no answer.") } // the run may not be listed at first
                    }
                }
            }
            if Date().timeIntervalSince(lastRead) > 300 { throw Problem(description: "The helper's answer could not be read in T3.") }
            try? await Task.sleep(for: .seconds(4))
        }
        throw Problem(description: "The helper took longer than half an hour. Look at it in T3.")
    }

    private func settleHelper(_ thread: String) {
        guard let helper, let node = Node.find(dispatcher: folder) else { return }
        Task { _ = try? await node.run([helper.t3ctl, "settle", "--thread", thread]) }
    }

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
        case .deliverable: pickedDeliverable = card; screen = .deliverables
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
            sent[item.id] = FollowedAnswer(card: item.id, window: AnswerWindow(askAt: now), title: item.title, at: now)
            outbox.finish(item.id)
            say("Sample board: nothing was sent")
            return .notSent("")
        }
        let from = folder
        let result = await send(item, from: from)
        switch result {
        case .sent(let window):
            if folder == from {
                sent[item.id] = FollowedAnswer(card: item.id, window: window, title: item.title, at: Date())
                comments[item.id, default: []].append(TrelloComment(at: Date(), text: item.text))
            }
            say("Answer sent. The dispatcher reads it within a minute.")
        case .notSent(let why): giveBack(item, "This answer was not sent. \(why)")
        case .unsure(let why): giveBack(item, why)
        }
        outbox.finish(item.id)
        if case .sent = result { return result }
        commentsSeen[item.id] = nil // read the question again
        // Read again soon to show where it went, unless Trello asked for a pause.
        switch result { case .notSent(let why), .unsure(let why): if !why.contains(trelloBusy) { hurryTrello() }; default: break }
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
        for (id, s) in sent where !s.finished {
            var f = s
            let message = f.update(outcome(card: id, sent: s.window, dispatcher: data), now: now)
            if f == s { continue }
            if f.pickedAt != nil { sent[id] = f; hurryTrello(); say("The dispatcher got your answer.") }
            else if f.finished { sent[id] = nil } // lost or stopped: it can be answered again
            else { sent[id] = f } // warned, still followed
            if let message { troubles.append(AnswerTrouble(title: s.title, message: message, card: id)) }
        }
    }

    private func hurryTrello() { if !schedule.backingOff { nextTrello = .distantPast } }

    private func saveOutbox() {
        guard !sample else { return }
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        do {
            try JSONEncoder().encode(outbox).write(to: outboxFile, options: .atomic)
            outboxSaveFailed = false
        } catch {
            if !outboxSaveFailed { say("Cherry Flow could not save answers on their way (\(error.localizedDescription)). If it quits now, it can't tell you about them later.") }
            outboxSaveFailed = true
        }
    }

    private func saveFollowing() {
        guard !sample else { return }
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(sent.values.filter { !$0.finished }.sorted { $0.at < $1.at }).write(to: followingFile, options: .atomic)
    }

    // MARK: Opening pages

    func open(_ url: URL) {
        // Cherry Flow cards have no web page: their links, and Trello links to them, open the card panel.
        if url.scheme == "cherryflow" || (onCherry && url.host == "trello.com" && url.path.hasPrefix("/c/")) {
            let key = url.lastPathComponent
            if let t = snapshot.tasks.first(where: { $0.id == key || $0.shortLink == key }) { openTask = t.id; loadDetails(t.id) } else { say("That card is not on the board any more") }
            return
        }
        if !sample { NSWorkspace.shared.open(url) } else { say("Sample board: this would open \(url.host ?? "a page")") }
    }

    // MARK: Cherry Flow only: moving, comments, new tasks

    /// The card's text and latest comments, read again each time its panel opens.
    func loadDetails(_ card: String) {
        guard onCherry else { return }
        let desc = trelloCard(card)?.desc ?? ""
        if sample { details[card] = CardDetails(desc: desc, comments: comments[card] ?? []); return }
        Task {
            guard let reader = try? await trelloAccess().reader else { return }
            let r = await Web.load(reader.comments(card: card))
            let found = r.status == 200 ? (try? decodeComments(r.data)) : nil
            details[card] = CardDetails(desc: desc, comments: found ?? details[card]?.comments ?? [], problem: found == nil ? "The comments could not be read" : nil)
        }
    }

    /// Where a card may be moved from where it is now.
    func moves(for task: TaskItem) -> [ListKind] { onCherry ? [ListKind.ready, .backlog, .discarded].filter { canMove(from: task.list, to: $0) } : [] }

    /// Dragging cards onto a column. Returns whether anything was taken.
    @discardableResult func dropped(_ ids: [String], on kind: ListKind) -> Bool {
        guard onCherry else { return false }
        let tasks = ids.compactMap { task($0) }.filter { canMove(from: $0.list, to: kind) }
        for t in tasks { move(t, to: kind) }
        if tasks.isEmpty, !ids.isEmpty { say("Cards go by hand only to Ready, Backlog or Discarded") }
        return !tasks.isEmpty
    }

    func move(_ task: TaskItem, to kind: ListKind) {
        guard onCherry, canMove(from: task.list, to: kind), !busyCards.contains(task.id) else { return }
        if sample { say("Sample board: \(task.title) would move to \(kind.rawValue)"); return }
        guard let list = lists[kind] else { say("\(kind.rawValue) is not on the board"); return }
        busyCards.insert(task.id)
        Task {
            defer { busyCards.remove(task.id) }
            let r = await Web.load(CherryWriter().move(card: task.id, toList: list))
            say(r.status == 200 ? "Moved to \(kind.rawValue)" : "Not moved. \(agentError(r))")
            hurryTrello()
        }
    }

    /// A comment as the user, on any card. The dispatcher reads `override:` and answers from it as it did on Trello.
    func comment(on card: String) {
        let text = (commentDrafts[card] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard onCherry, !text.isEmpty, !busyCards.contains(card) else { return }
        if text.utf16.count > 16_384 { say("A comment takes at most 16,384 characters"); return }
        if sample { commentDrafts[card] = nil; say("Sample board: nothing was sent"); return }
        busyCards.insert(card)
        Task {
            defer { busyCards.remove(card) }
            let r = await Web.load(CherryWriter().comment(card: card, text: text))
            if r.status == 200 {
                commentDrafts[card] = nil
                details[card]?.comments.insert(TrelloComment(at: Date(), text: text), at: 0)
                commentsSeen[card] = nil
                say("Comment added")
                hurryTrello()
            } else { say("Not sent. \(agentError(r))") }
        }
    }

    /// The repos the dispatcher serves, for a new task.
    var taskRepos: [String] { (repos ?? []).sorted() }
    /// The project a repo's cards already use, for the title prefix.
    func project(of repo: String) -> String? { snapshot.tasks.first { $0.repo == repo }?.project }

    /// A helper drafts the card from a few lines, in its own T3 thread that changes nothing.
    func draftTask(project: String, repo: String, request: String) {
        guard onCherry, !taskDraft.working, !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        taskDraft = TaskDraftState(working: true)
        if sample {
            Task { try? await Task.sleep(for: .seconds(1.5)); taskDraft = TaskDraftState(title: "[\(project)] \(request.prefix(60))", desc: "Repo: \(repo)\nDepends on: none\n\n## Goal\n\(request)\n## Acceptance criteria\n- (sample: a helper writes these on your own board)") }
            return
        }
        let open = snapshot.tasks.filter { $0.project == project && ![.done, .discarded].contains($0.list) }.prefix(40).map { "\($0.id) \($0.title)" }
        Task {
            do {
                guard let helper, let setup = helper.repos[repo] else { throw Problem(description: "The dispatcher has no T3 project for \(repo)") }
                guard let node = Node.find(dispatcher: folder) else { throw Problem(description: "The node command was not found") }
                let said = try await node.run(prompt: taskDraftPrompt(project: project, repo: repo, request: request, cards: Array(open))) {
                    [helper.t3ctl, "new", "--project", setup.project, "--title", "Cherry Flow new task", "--provider", "claudeAgent", "--model", "claude-sonnet-5-5", "--prompt-file", $0]
                }
                guard let thread = startedThread(said) else { throw Problem(description: "T3 did not name the new thread") }
                taskDraft.thread = thread
                await followDraft(thread)
            } catch { taskDraft = TaskDraftState(problem: "The helper could not start: \(error)") }
        }
    }

    private func followDraft(_ thread: String) async {
        let begun = Date()
        while taskDraft.thread == thread, Date().timeIntervalSince(begun) < 900 {
            try? await Task.sleep(for: .seconds(4))
            if t3Token == nil { t3Token = try? await Keychain.read(service: "cherry-flow", account: "t3-token") }
            guard let token = t3Token, let runtime = T3.runtime(), let base = try? t3BaseURL(runtimeJSON: runtime) else { continue }
            let r = await Web.load(t3ThreadRequest(base: base, token: token, thread: thread)), data = r.data
            guard let talk = await Task.detached(operation: { decodeTalk(data) }).value, !talk.working, Date().timeIntervalSince(begun) > 20,
                  let answer = talk.turns.last?.answer else { continue }
            if let d = parseTaskDraft(answer) { taskDraft = TaskDraftState(title: d.title, desc: d.desc, thread: thread) }
            else { taskDraft = TaskDraftState(problem: "The helper answered without a card. Its answer:\n\(answer.prefix(1500))", thread: thread) }
            if let helper, let node = Node.find(dispatcher: folder) { _ = try? await node.run([helper.t3ctl, "settle", "--thread", thread]) }
            return
        }
        if taskDraft.thread == thread { taskDraft = TaskDraftState(problem: "No draft after 15 minutes. Look at the thread \"Cherry Flow new task\" in T3.") }
    }

    func forgetDraft() { taskDraft = TaskDraftState() }

    /// Creates the task as the user. Returns false when it was not created, after saying why.
    func createTask(title: String, desc: String, in kind: ListKind) async -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard onCherry, [.toDo, .backlog].contains(kind), !title.isEmpty else { return false }
        if desc.utf16.count > 16_384 { say("A description takes at most 16,384 characters"); return false }
        if sample { say("Sample board: nothing was created"); return true }
        guard let list = lists[kind] else { say("\(kind.rawValue) is not on the board"); return false }
        let r = await Web.load(CherryWriter().create(list: list, name: title, desc: desc))
        guard r.status == 200 else { say("Not created. \(agentError(r))"); return false }
        let id = (try? JSONSerialization.jsonObject(with: r.data) as? [String: Any])?["id"] as? String ?? ""
        say("Created \(id) in \(kind.rawValue)")
        taskDraft = TaskDraftState()
        hurryTrello()
        return true
    }

    private func agentError(_ r: (status: Int?, data: Data)) -> String {
        if let message = (try? JSONSerialization.jsonObject(with: r.data) as? [String: Any])?["error"] as? String { return message }
        return r.status.map { "CherryAgent answered with error \($0)." } ?? "CherryAgent did not answer. Is it running?"
    }

    private func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled { notice = nil } }
    }
}
