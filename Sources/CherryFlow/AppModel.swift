import AppKit
import CherryCore
import Observation

enum Screen: String, CaseIterable, Identifiable {
    case overview = "Overview", decisions = "Decisions", board = "Board", backlog = "Backlog", discarded = "Discarded"
    var id: String { rawValue }
}

/// Reads the three sources on a schedule and turns them into one snapshot. It has no way to change any of them.
@MainActor @Observable
final class AppModel {
    private(set) var snapshot = BoardSnapshot()
    private(set) var cycles: [String: CycleTime] = [:] // by project, "" for all
    private(set) var files = Source<DispatcherData>()
    private(set) var trello = Source<[TrelloList]>()
    private(set) var t3 = Source<T3Activity>()
    private(set) var now = Date()
    private(set) var loaded = false
    private(set) var notice: String?

    var screen = Screen.overview
    var project: String?
    var topic: String?
    var openTask: String?
    var pickedDecision: String?

    var folder: String {
        didSet { UserDefaults.standard.set(folder, forKey: "dispatcherFolder"); filesStamp = ""; trelloReader = nil; if lastTrelloStatus != 429 { nextTrello = .distantPast } }
    }

    private let sample: Bool
    // Bookkeeping. No screen shows these, so changing them must not redraw anything.
    @ObservationIgnored private var started = false
    @ObservationIgnored private var comments: [String: [TrelloComment]] = [:]
    @ObservationIgnored private var commentsSeen: [String: Date] = [:]
    @ObservationIgnored private var trelloReader: TrelloReader?
    @ObservationIgnored private var schedule = PollSchedule()
    @ObservationIgnored private var lastTrello = Date.distantPast
    @ObservationIgnored private var nextTrello = Date.distantPast
    @ObservationIgnored private var nextT3 = Date.distantPast
    @ObservationIgnored private var lastTrelloStatus = 200
    @ObservationIgnored private var t3Token: String?
    @ObservationIgnored private var filesStamp = ""
    @ObservationIgnored private var configStamp: String?
    @ObservationIgnored private var unread: Set<String> = []
    @ObservationIgnored private var repos: Set<String>?
    @ObservationIgnored private var colors = TopicColors()
    private var colorIndex: [String: Int] = [:]
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    private let colorsFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Cherry Flow/topic-colors.json")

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
        readFiles()
        if now >= nextTrello { await readTrello() }
        if now >= nextT3 { await readT3() }
        rebuild()
    }

    /// Someone is looking again, so the slow schedule no longer fits. A back-off after 429 stays.
    private func becameVisible() {
        if lastTrelloStatus != 429 { nextTrello = min(nextTrello, lastTrello.addingTimeInterval(60)) }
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
            guard let s = try? Data(contentsOf: state), let e = try? Data(contentsOf: events) else { throw Problem(description: "The dispatcher folder could not be read") }
            guard let cards = try? loadState(s) else { throw Problem(description: "state.json could not be understood") }
            return DispatcherData(cards: cards, events: loadEvents(e))
        }
        let configNow = stamp.split(separator: "|").last.map(String.init)
        if configNow != configStamp { configStamp = configNow; trelloReader = nil } // the board or the Keychain item may have changed
        struct Served: Decodable { struct Repo: Decodable {}; var repos: [String: Repo] }
        repos = (try? Data(contentsOf: config)).flatMap { try? JSONDecoder().decode(Served.self, from: $0) }.map { Set($0.repos.keys) }
        filesStamp = stamp
    }

    private func makeTrelloReader() async throws -> TrelloReader {
        struct Config: Decodable { struct K: Decodable { var service: String }; var boardId: String; var keychain: K }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")), let c = try? JSONDecoder().decode(Config.self, from: data) else {
            throw Problem(description: "config.json could not be read")
        }
        let key = try await Keychain.read(service: c.keychain.service, account: "trello-key")
        let token = try await Keychain.read(service: c.keychain.service, account: "trello-token")
        return TrelloReader(boardID: c.boardId, key: key, token: token)
    }

    private func readTrello() async {
        var status = 0
        let from = folder
        do {
            let reader: TrelloReader
            if let known = trelloReader { reader = known } else { reader = try await makeTrelloReader() }
            guard folder == from else { return } // changed while we waited: the next tick starts over
            trelloReader = reader
            let board = await Web.get(reader.board())
            guard folder == from else { return }
            status = board.status ?? 0
            if status == 401 { trelloReader = nil } // read the key and token again next time
            guard status == 200 else { throw Problem(description: board.status.map { "Trello answered with error \($0)" } ?? "Trello did not answer") }
            let lists = try decodeLists(board.data)
            trello = Source(value: lists, lastGood: now)
            status = await readComments(of: lists, with: reader)
            if !unread.isEmpty { trello.problem = unread.count == 1 ? "1 question could not be read" : "\(unread.count) questions could not be read" }
        } catch {
            trello = refreshed(trello, at: now) { throw error }
        }
        lastTrello = Date()
        lastTrelloStatus = status
        nextTrello = lastTrello.addingTimeInterval(schedule.next(visible: windowVisible, lastStatus: status))
    }

    /// Only for cards that wait for the user, and only when something changed on them.
    private func readComments(of lists: [TrelloList], with reader: TrelloReader) async -> Int {
        let waiting = lists.filter { ListKind(listName: $0.name) == .needsYou }.flatMap(\.cards).filter { needsComments(card: $0, fetched: commentsSeen) }
        unread = Set(waiting.map(\.id))
        var worst = 200
        for card in waiting {
            let r = await Web.get(reader.comments(card: card.id))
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
        let r = await Web.get(t3ShellRequest(base: base, token: token))
        // Old activity would make every running task look stuck, so a failed read clears it.
        if r.status == 401 || r.status == 403 { t3Token = nil } // it may have been replaced in the Keychain
        if let problem = t3Problem(status: r.status) { t3 = Source(lastGood: t3.lastGood, problem: problem); return }
        do { t3 = Source(value: try decodeShell(r.data), lastGood: now) }
        catch T3SelfTest.missing(let field) { t3 = Source(lastGood: t3.lastGood, problem: "This T3 version is not supported yet (no \(field))") }
        catch { t3 = Source(lastGood: t3.lastGood, problem: "This T3 version is not supported yet") }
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
    var decisions: [Decision] { snapshot.decisions(project: project) }
    var currentDecision: Decision? { decisions.first { $0.card?.id == pickedDecision } ?? decisions.first }
    func task(_ id: String?) -> TaskItem? { snapshot.tasks.first { $0.id == id } }

    /// One line per source that is missing or out of date.
    var problems: [String] {
        func line(_ name: String, _ problem: String?, _ good: Date?) -> String? {
            problem.map { p in good.map { "\(name): \(p). Last read \($0.formatted(date: .omitted, time: .shortened))" } ?? "\(name): \(p)" }
        }
        return [line("Dispatcher", files.problem, files.lastGood), line("Trello", trello.problem, trello.lastGood), line("T3", t3.problem, t3.lastGood)].compactMap { $0 }
    }

    // MARK: Actions. They copy text and open pages, nothing else.

    func choose(_ option: DecisionOption, for decision: Decision) {
        guard let card = decision.card else { return }
        switch option.action {
        case .copyAndOpen(let text): copyAndOpen(text, card: card)
        case .openPR(let url): open(url)
        case .openCard: open(card.url)
        }
    }

    func copyAndOpen(_ text: String, card: TaskItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        open(card.url)
        say("Answer copied. Paste it as a comment on the card.")
    }

    func open(_ url: URL) { if !sample { NSWorkspace.shared.open(url) } else { say("Sample board: this would open \(url.host ?? "a page")") } }

    private func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled { notice = nil } }
    }
}
