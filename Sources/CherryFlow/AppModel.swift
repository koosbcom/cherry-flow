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
    static let shared = AppModel(sample: BoardPerf.sample || CommandLine.arguments.contains("--sample"))

    private(set) var snapshot = BoardSnapshot()
    private(set) var boardProjection = BoardProjection(snapshot: BoardSnapshot())
    private(set) var boardSelection = BoardProjection(snapshot: BoardSnapshot()).selection()
    private(set) var cycles: [String: CycleTime] = [:] // by project, "" for all
    /// Reviews per finished task by repo, last 14 days (step 7).
    private(set) var reviewLoad: [RepoReviews] = []
    private(set) var files: Source<DispatcherData> {
        get { dispatcherSource.state }
        set {
            if newValue.value != dispatcherSource.state.value { invalidateCardRelationsIndex() }
            dispatcherSource.state = newValue
        }
    }
    private(set) var trello: Source<[TrelloList]> {
        get { boardSource.state }
        set {
            if newValue.value != boardSource.state.value {
                invalidateCardRelationsIndex()
                cardsByID = Dictionary(newValue.value?.lazy.flatMap(\.cards).map { ($0.id, $0) } ?? [],
                                       uniquingKeysWith: { first, _ in first })
            }
            boardSource.state = newValue
        }
    }
    private(set) var t3: Source<T3Activity> {
        get { activitySource.state }
        set { activitySource.state = newValue }
    }
    private let dispatcherSource = BoardSource<DispatcherData>()
    private let boardSource = BoardSource<[TrelloList]>()
    private let activitySource = BoardSource<T3Activity>()
    @ObservationIgnored private var boardRefresh = BoardRefresh()
    @ObservationIgnored private var boardFeatureRefresh = BoardFeatureRefresh()
    private var cardsByID: [String: TrelloCard] = [:]
    private(set) var now: Date
    private(set) var loaded = false
    private(set) var notice: String?
    private(set) var outbox = Outbox() { didSet { saveOutbox() } }
    private(set) var troubles: [AnswerTrouble] = []
    private var sent: [String: FollowedAnswer] = [:] { didSet { saveFollowing() } } // by card id, kept in following.json
    private(set) var warnings: [String] = [] // what the watcher says is wrong now
    private(set) var notificationProblem: String?
    private var settling: Set<String> = [] // just answered, and still on screen while the choice lights up

    var screen = Screen.overview
    var project: String? {
        get { boardSelection.project }
        set { selectBoard(project: newValue, topic: topic) }
    }
    var topic: String? {
        get { boardSelection.topic }
        set { selectBoard(project: project, topic: newValue) }
    }
    var openTask: String? {
        didSet {
            if let openTask, openTask != oldValue, detailSource == detailSnapshotSource {
                openCardDetails(openTask)
            }
        }
    }
    var pickedDecision: String?
    var pickedDeliverable: String?
    var testPanel = TestPanelState() // step 12: link checks, wording in progress, problems; see AppModel+TestPanel.swift
    private(set) var book = DeliverableBook()
    /// Step 8: per project, default stages and environments (projects.json).
    private(set) var projectBook = ProjectBook()
    /// Step 8: each project's vault, its repo and what waits to be written.
    private(set) var vaultStatus: [VaultProjectStatus] = []
    func setVaultStatus(_ status: [VaultProjectStatus]) { vaultStatus = status } // step 9's vault moves
    // Step 9: Settings. Each part's extension file (AppModel+Settings9/Vaults9/Models9/Nudges9) uses these.
    var appSettings = AppSettings()            // settings.json
    var settingsProblems: [String] = []        // what the last change could not do, shown in Settings
    var settingsFileProblem: String?           // settings.json or projects.json could not be read and was kept aside
    @ObservationIgnored var nudgeBook = NudgeBook() // nudges.json
    var vaultMoves: [String: String] = [:]     // project → what its move or adoption is doing now
    var modelIDs: [String: [String]]?          // CLI model suggestions by provider; nil until read
    var toolCheck: [String: ToolCheckResult] = [:]      // tool → version or problem, from Settings ▸ Advanced ▸ Check
    // Step 10: Add project… (AppModel+AddProject10.swift, project-drafts.json). One draft at a time.
    var projectDraft: ProjectDraft?
    var addingProject = false                  // the Add project… window is open
    var projectBusy: String?                   // what Add project… is doing now ("Reading the folders", "Creating acme/x"…)
    var projectProblem: String?                // what failed before Lock (detection, an interviewer turn); retryProjectStep tries again
    var projectWarnings: [String] = []         // what the sheet's rules loosen (part 3's ruleWarnings): shown, never blocking
    var projectStartForm: (name: String, repos: [GitHubRepo]) = ("", [])
    var projectGitHubPicker = GitHubPickerState()
    // CF-422: Add repo… (AppModel+AddRepo.swift), apart from projectDraft so Add project… and Add repo… never share state.
    enum AddRepoHost { case main, settings }
    var repoDraft: RepoDraft?
    var repoDraftHost: AddRepoHost?            // which window presents AddRepoSheet (CF-500)
    var repoReadingProject: String?            // target project of an in-flight startAddRepo read, updated on rename (CF-500 F5)
    var repoBusy: String?                      // what Add repo… is doing now
    @ObservationIgnored var sendingRepoRemovalNotices = false
    @ObservationIgnored var restoredRepoRemovalOverrides = false
    var repoProblem: String?                   // why Add repo… did not open or could not read the folders
    /// Step 8: "Create private repo <owner>/<project>-vault?", asked once per project.
    var repoOffer: RepoOffer?
    // Step 12: the chat (AppModel+Chat12.swift). Kept here, not in a view, so it lives across screens until New chat.
    var chat: ChatSession = { var c = ChatSession(); c.owner = ChatOwner(); return c }() { // the owner lets New chat stop an old turn's writes
        didSet { playChatSounds(from: oldValue) } // CF-356: one sound per send and one per answer (AppModel+ChatSounds.swift)
    }
    /// CF-356: the chat's sounds are off. Kept in UserDefaults so the choice survives a relaunch.
    var chatSoundsMuted = UserDefaults.standard.bool(forKey: chatSoundsMutedKey) {
        didSet { UserDefaults.standard.set(chatSoundsMuted, forKey: chatSoundsMutedKey) }
    }
    @ObservationIgnored var sessionCloneWork: Task<SessionCloneRun, Never>?
    @ObservationIgnored var preparedFeatureClones: Set<String> = []
    @ObservationIgnored var chatCloneKey: SessionKey?
    @ObservationIgnored var chatCloneWork: Task<SessionCloneRun, Never>?
    @ObservationIgnored var chatClonesReported = false
    var chatOpen = false
    var chatDraft = ""
    var chatAttachments: [ChatAttachment] = [] // staged files attached before sending
    var chatAttachmentProblem: String? // clear refusal when a picked or dropped file exceeds limits
    var chatApplying: Set<String> = [] // proposal ids whose Apply read or write is in flight
    @ObservationIgnored var chatEpoch = 0 // bumped by New chat, so a turn or write still running belongs to no conversation
    @ObservationIgnored var chatProjectAsked: String? // the one project this conversation's Claude session has read
    @ObservationIgnored var chatBusyCards: Set<String> = [] // cards a chat Apply is reading or writing, from its check to its write
    @ObservationIgnored private(set) var repoBusinesses: [String: String] = [:] // config.json's repo → business, for step 12's chat
    @ObservationIgnored private(set) var configBusinesses: Set<String> = [] // config.json's businesses, for step 12's chat
    @ObservationIgnored private(set) var configServedRepos: Set<String> = [] // config.json's own repo keys, avoiding disk reads during UI renders (CF-506)
    private(set) var servedReposVersion: UInt64 = 0 // bumped only when config.json repos/businesses change (CF-506)
    private(set) var boardCards: [FeatureCard] = []
    var jobProblems: [String: String] = [:] // what a helper could not do, by deliverable (set by AppModel+SinglePR14.swift too)
    private(set) var starting: Set<String> = [] // deliverables whose helper is being started
    var pickedGroup: String? // shown instead of a decision: a group's reply, or `AppModel.noChecks`
    static let noChecks = "\u{0}no checks"
    var forward = true // which side the next decision comes from
    private(set) var talks: [String: HelperTalk] = [:] // questions to the helper, by card and question, see `choiceKey`
    var talkDrafts: [String: String] = [:]
    /// Per decision (its choice key), the turn a ready-question button sent and which ready question it was. Set with that turn and
    /// removed when the turn is rolled back, so typed text never shows as a caption. The helper always gets the English question.
    var presetAsked: [String: PresetTurn] = [:]
    var drafts: [String: String] = [:] // typed answers by card id
    private(set) var reviews: [String: FailedReview] = [:] // by card id
    var leftOut: [String: Set<Int>] = [:] // findings the user does not want fixed, by card and question, see `choiceKey`
    var rest: [String: FailedReview.Rest] = [:]
    /// Where the cards live, from the dispatcher's config.json. Moving, new tasks and free comments exist only on Cherry Flow.
    private(set) var store: CardStore
    var onCherry: Bool { if case .cherry = store { true } else { sample } }
    var storeName: String { if case .cherry = store { "Cherry Flow" } else { "Trello" } }
    private(set) var details: [String: CardDetails] = [:]
    @ObservationIgnored private let detailReads = CardDetailReads()
    @ObservationIgnored private var detailRecency: [String] = []
    @ObservationIgnored private(set) var detailSource = UUID()
    @ObservationIgnored private var detailSnapshotSource: UUID?
    var shipped13 = Shipped13State() // step 13: stage notes and pins questions asked for, the repo's main
    var update17 = Update17State() // CF-371: a newer release on GitHub, and the tag whose line was closed
    @ObservationIgnored var singlePR14 = SinglePRState() // CF-277: done tasks already sent to each repo's single PR
    @ObservationIgnored var worktrees15 = WorktreeCleanupState() // CF-288: Done cards whose worktree was already tried
    var singlePRErrors: [String: [String: String]] = [:] // CF-277: deliverable → repo → gh's failure, until that repo syncs
    var cliLink16: String? // CF-302: why the fixed cherry-flow link could not be made, see AppModel+CLILink16.swift
    var sendBack15 = SendBackState() // CF-287: cards sent back to the builder from approval, saved across restarts
    var credentials16 = CredentialsState() // CF-307: the open credentials sheet, see AppModel+Credentials16.swift
    var projectRulesScreen: ProjectRulesScreen? // CF-413: the open Rules… sheet, see AppModel+ProjectRules.swift
    var credentialWaits16: [Decision] = [] // CF-308: cards in To Do waiting for a credential name, see AppModel+Credentials16.swift
    var delivered16 = DeliveredState() // CF-312: decision cards marked delivered from the Decisions screen
    var commentDrafts: [String: String] = [:]
    var cardRelationsDrafts: [CardRelationsDraftKey: CardRelationsDraft] = [:] // CF-504: pending repository & dependency edits bound to card origin
    var resolvedCardInfo: [CardRelationsOrigin: [String: ResolvedCardInfo]] = [:] // CF-504: archived/single-card lookups cached per board origin
    @ObservationIgnored var unresolvedCardProbes: [CardRelationsOrigin: Set<String>] = [:] // CF-504: avoids re-polling truly missing deps every board tick
    @ObservationIgnored var savedCardDescriptions: [CardRelationsDraftKey: SavedCardDescription] = [:] // CF-504: guards saved edits against stale board polls
    @ObservationIgnored var boardWriteSeq: UInt64 = 0 // CF-504: monotonic write counter for board read reconciliation
    var cardRelationsIndexRevision: UInt64 = 0 // lets panels observe when their cached board data changes
    @ObservationIgnored var cachedCardRelationsIndex: (revision: UInt64, origin: CardRelationsOrigin, index: CardRelationsBoardIndex)?
    @ObservationIgnored var cachedDependencyPickerOptions: (revision: UInt64, origin: CardRelationsOrigin, cardID: String, excluding: [String], options: (project: [CardDependencyOption], other: [CardDependencyOption]))?
    private(set) var busyCards: Set<String> = [] // a move or comment is on its way
    private(set) var taskDraft = TaskDraftState()

    var folder: String {
        didSet {
            UserDefaults.standard.set(folder, forKey: "dispatcherFolder")
            guard folder != oldValue else { return }
            filesStamp = ""; invalidateBoardReads()
            sent = [:]; faults = []; verdicts = [:]
            readFolder = nil
            resetCardDetails()
            if startingPoll {
                files = Source(); filesFolder = nil
                clearInitialBoard()
            }
            newChat() // its proposals were checked against the other board
            watcher = Watcher() // another board, so what waits there is not news
            for item in outbox.items where !item.sending {
                _ = outbox.undo(item.id)
                giveBack(item, String(localized: "This answer was not sent, because the dispatcher folder was changed.", table: "AppMessages", bundle: .cherry))
                chatAnswerSettled(card: item.id, event: .notSent(String(localized: "The dispatcher folder was changed.", table: "AppMessages", bundle: .cherry)))
            }
            hurryTrello()
            if startingPoll { startPolling() }
        }
    }

    let sample: Bool
    var kitInstallWarning: String?
    /// Opens the main window. Only a view can do that, so the first one to appear puts it here.
    @ObservationIgnored var openMain: () -> Void = {}
    // Bookkeeping. No screen shows these, so changing them must not redraw anything.
    @ObservationIgnored private var started = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var startingPoll = false
    @ObservationIgnored private var initialReadsPending = false
    @ObservationIgnored private var boardReadVersion = 0
    private let startupSupport: Task<StartupSupport, Never>
    private let sampleStartup: Task<SampleStartup, Never>?
    @ObservationIgnored private(set) var comments: [String: [TrelloComment]] = [:] // readable by step 12's chat
    @ObservationIgnored private var commentsSeen: [String: Date] = [:]
    // CF-412: the standalone release jobs of this session (AppModel+ReleaseRule.swift). Nothing about them is stored on disk.
    @ObservationIgnored var releasesInProgress: Set<String> = []
    @ObservationIgnored var releaseWorker: Task<Void, Never>?
    @ObservationIgnored var refactorWorker: Task<Void, Never>? // CF-470
    /// Cards whose comments were read fresh for the release check, by board (`releaseBoardKey`).
    @ObservationIgnored var releaseCommentsRead: Set<String> = []
    /// Jobs whose PR GitHub says was merged before `releaseSince`: never a release, so not read again this session.
    @ObservationIgnored var releaseMergedBefore: Set<String> = []
    /// Lines whose comment could not be sent yet, by board and card, sent again on later refreshes.
    @ObservationIgnored var releasePending: [ReleasePendingLine] = []
    /// CF-467: when the merges of projects with release on were last read for jobs.
    @ObservationIgnored var mergeReleaseScanAt: Date?
    @ObservationIgnored private var access: (reader: TrelloReader, writer: TrelloWriter)?
    @ObservationIgnored private var schedule = PollSchedule()
    @ObservationIgnored private var lastTrello = Date.distantPast
    @ObservationIgnored private var nextTrello = Date.distantPast
    @ObservationIgnored private var bookBoard: String? // nil while the file of this board was not read
    @ObservationIgnored private var triedBoard: String?
    @ObservationIgnored private(set) var trelloBoard: String?
    @ObservationIgnored private(set) var trelloBoardCanonical: String? // CF-288: the board's own id from the last board read
    @ObservationIgnored private(set) var trelloStore: CardStore?
    /// CF-312: the store the board on screen was read from, and when that read began.
    @ObservationIgnored private(set) var snapshotStore: CardStore?
    @ObservationIgnored private(set) var boardReadBegun: Date?
    @ObservationIgnored private var readBegun: Date?
    /// CF-312: the dispatcher folder the board on screen, and the dispatcher's files, were read from.
    @ObservationIgnored private(set) var snapshotFolder: String?
    @ObservationIgnored private(set) var readFolder: String?
    @ObservationIgnored private(set) var filesFolder: String?
    @ObservationIgnored private(set) var lists: [ListKind: String] = [:] // list ids on Cherry Flow, from the last board read
    @ObservationIgnored private var bookSaveFailed = false
    @ObservationIgnored private var followedJobs: Set<String> = []
    @ObservationIgnored private(set) var helper: HelperSetup? // readable by step 10's Add project…
    @ObservationIgnored private var helperThreads = HelperThreads()
    @ObservationIgnored private var following: Set<String> = [] // conversations being read again and again
    @ObservationIgnored private var briefsStarting: Set<String> = [] // decisions whose brief thread is being started, see `choiceKey`
    @ObservationIgnored private var fixesSent: Set<String> = [] // threads that were asked for their one fix
    @ObservationIgnored private var wantTurns: [String: (count: Int, since: Date)] = [:] // by thread: how many questions its reader waits for, and since when
    @ObservationIgnored private var verdicts: [String: String] = [:] // complete reviews by T3 thread
    @ObservationIgnored private var verdictsTried: [String: Date] = [:]
    @ObservationIgnored private var trelloBegun = Date.distantPast
    @ObservationIgnored private var watcher = Watcher()
    @ObservationIgnored private(set) var vaultSync: VaultSync? // readable by step 9's vault moves
    @ObservationIgnored private var vaultBusy = false
    @ObservationIgnored private var digesting: Set<String> = []
    @ObservationIgnored var notifier: Notifier? // internal for step 9's nudges
    @ObservationIgnored private var faults: [DispatcherFault] = []
    @ObservationIgnored private var awakeSince = Date()
    @ObservationIgnored private var lastTick = Date()
    @ObservationIgnored private var freeBytes: Int64?
    @ObservationIgnored private var nextDisk = Date.distantPast
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var nextT3 = Date.distantPast
    @ObservationIgnored private var t3ReadVersion = 0
    @ObservationIgnored private var t3Token: String?
    @ObservationIgnored private var filesStamp = ""
    @ObservationIgnored private var configStamp: String?
    @ObservationIgnored private var unread: Set<String> = []
    @ObservationIgnored private(set) var repos: Set<String>? // readable by step 12's chat
    @ObservationIgnored private var colors = TopicColors()
    private var colorIndex: [String: Int] = [:]
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Cherry Flow")
    private let colorsFile = AppModel.support.appendingPathComponent("topic-colors.json")
    private let helperFile = AppModel.support.appendingPathComponent("conversations.json")
    private let watcherFile = AppModel.support.appendingPathComponent("notified.json")
    private let outboxFile = AppModel.support.appendingPathComponent("answers.json")
    private let followingFile = AppModel.support.appendingPathComponent("following.json")
    private var outboxSaveFailed = false
    private let calibrationFile = AppModel.support.appendingPathComponent("calibration.json")

    typealias DetailCommentLoader = @MainActor (String, CardRelationsOrigin) async -> [TrelloComment]?

    @ObservationIgnored private let detailCommentLoader: DetailCommentLoader
    @ObservationIgnored private var lastPanelCard: String?

    init(sample: Bool, dispatcherFolder: String? = nil, store: CardStore = .trello, detailCommentLoader: DetailCommentLoader? = nil) {
        self.sample = sample
        self.store = store
        self.detailCommentLoader = detailCommentLoader ?? Self.readDetailComments
        let home = FileManager.default.homeDirectoryForCurrentUser
        let stored = BoardPerf.active ? nil : UserDefaults.standard.string(forKey: "dispatcherFolder")
        let found = DispatcherFolder.resolve(stored: dispatcherFolder ?? stored, home: home)
        folder = found.folder
        // A saved folder that leads to Cherry Flow's dispatcher folder is stored once as the real path (didSet does not run in init).
        if found.rewrite { UserDefaults.standard.set(DispatcherFolder.standard(home: home), forKey: "dispatcherFolder") }
        let support = Self.support, at = Date()
        now = at
        startupSupport = Task.detached(priority: .userInitiated) { StartupSupport(at: support, sample: sample) }
        sampleStartup = sample ? Task.detached(priority: .userInitiated) { SampleStartup(now: at) } : nil
    }

    @discardableResult func start() -> Task<Void, Never>? {
        guard !started else { return nil }
        started = true
        let launchVersion = boardReadVersion
        return Task {
            let saved = await startupSupport.value
            if let colors = saved.colors { self.colors = colors }
            if let calibration = saved.calibration { self.calibration = calibration }
            if let sampleStartup { showSample(await sampleStartup.value) }
            else { startServices(saved, sameFolder: launchVersion == boardReadVersion) }
        }
    }

    private func showSample(_ s: SampleStartup) {
        files = Source(value: s.dispatcher, lastGood: now); trello = Source(value: s.lists, lastGood: now); t3 = Source(value: s.t3, lastGood: now)
        comments = s.comments
        book = s.book
        boardCards = s.cards
        boardRefresh = s.refresh
        if let presentation = s.presentation { publishBoard(presentation) }
        finishBoardRefresh()
        if BoardPerf.active { BoardPerf.record("mass \(s.lists.flatMap(\.cards).count) \(snapshot.projects.count)") }
        // `--sample --open-card sample-39` opens that card's panel, for screenshots of the panel.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--open-card"), i + 1 < args.count { screen = .board; openTask = args[i + 1] }
        if let n = FlyProbe.cards { openFlyProbe(n) }
        if DeliverableProbe.on { screen = .deliverables }
    }

    private func startServices(_ saved: StartupSupport, sameFolder: Bool) {
        // Answers that were on their way when the app quit are announced, never sent late.
        for item in saved.outbox?.items ?? [] { giveBack(item, afterQuitting(item)) }
        saveOutbox()
        // Answers on a card that the dispatcher had not picked up yet are followed for one day.
        if sameFolder, let old = saved.following {
            sent = Dictionary(old.filter { !$0.finished && Date().timeIntervalSince($0.at) < 86_400 }.map { ($0.card, $0) }, uniquingKeysWith: { a, _ in a })
        }
        if let helpers = saved.helpers { helperThreads = helpers }
        if sameFolder, let watcher = saved.watcher { self.watcher = watcher }
        clearChatAtLaunch()
        installCLILinkAtLaunch()
        startVaults()
        startWatching()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameVisible() }
        }
        startPolling()
    }

    private func startPolling() {
        pollTask?.cancel()
        startingPoll = true
        pollTask = Task {
            while !Task.isCancelled {
                let initial = startingPoll
                await tick(initial: initial)
                guard !Task.isCancelled else { return }
                startingPoll = !loaded
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    // MARK: Reading

    private func tick(initial: Bool) async {
        now = Date()
        if now.timeIntervalSince(lastTick) > 90 { awakeSince = now } // slept without telling us
        readFiles()
        followAnswers()
        guard await readBoardAndActivity(initial: initial, includeT3: !BoardPerf.active) else { return }
        let version = boardReadVersion
        let newReviews = await readReviews(initialVersion: initial ? version : nil)
        guard !Task.isCancelled, !initial || version == boardReadVersion else { return }
        if newReviews { rebuild() }
        endTalks()
        if initial { await followInitialDeliverables(version: version) }
        else { followDeliverables() }
        guard !Task.isCancelled, !initial || version == boardReadVersion else { return }
        syncVaults(initialVersion: initial ? version : nil)
        cleanWorktrees() // CF-288: a merged Done card's builder worktree goes
        settingsTick()
        checkBuild(now: now)
        if !BoardPerf.active { checkForUpdate(now: now) } // CF-371: once a day
        watch()
        lastTick = Date()
    }

    /// Someone is looking again, so the slow schedule no longer fits. A back-off after 429 stays.
    private func becameVisible() {
        if !schedule.backingOff { nextTrello = min(nextTrello, lastTrello.addingTimeInterval(60)) }
    }

    func readFiles() {
        if let migrated = migrateLoadedProjectRepos(at: projectsFile) { projectBook = migrated }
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
            guard let e = try? Data(contentsOf: events) else { throw Problem(description: String(localized: "The dispatcher folder could not be read", table: "AppMessages", bundle: .cherry)) }
            data.events = loadEvents(e)
            faults = loadFaults(e, since: now.addingTimeInterval(-3600))
            return data
        }
        if files.problem == nil { filesFolder = folder }
        let configNow = stamp.split(separator: "|").last.map(String.init)
        if configNow != configStamp { configStamp = configNow; invalidateBoardReads() } // the board or the Keychain item may have changed
        let nextStore = (try? Data(contentsOf: config)).map(cardStore) ?? .trello
        if nextStore != store {
            store = nextStore; Web.store = nextStore; access = nil; lists = [:]
            readFolder = nil
            resetCardDetails()
            newChat() // its proposals name the other store's cards and lists
            if startingPoll { clearInitialBoard() }
            hurryTrello()
        }
        readServedRepos()
        struct Board: Decodable { var boardId: String }
        if let id = (try? Data(contentsOf: config)).flatMap({ try? JSONDecoder().decode(Board.self, from: $0) })?.boardId, id != triedBoard {
            if triedBoard != nil || (trelloBoard.map { $0 != id } ?? false) {
                readFolder = nil
                resetCardDetails()
                if startingPoll { clearInitialBoard() }
                hurryTrello()
            }
            triedBoard = id
            openBook(id)
        }
        filesStamp = stamp
    }

    /// The repos the app serves and the helpers' T3 projects: config.json's, plus those Add project… added (step 10, building).
    func readServedRepos() {
        let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json"))
        struct Served: Decodable { struct Repo: Decodable {}; var repos: [String: Repo] }
        let own = data.flatMap { try? JSONDecoder().decode(Served.self, from: $0) }.map { Set($0.repos.keys) }
        let businesses = data.flatMap { dispatcherBusinesses(config: $0) } ?? []
        // Only the added repos the dispatcher kit will take (same rules as the overrides file).
        let added = acceptedAddedRepos(step9ByProject, configBusinesses: businesses, configRepos: own ?? [], configTaken: configTaken(data))
        let nextConfigServed = own ?? []
        let nextRepos = own.map { $0.union(added.keys) }
        let nextRepoBusinesses = data.map(configRepoBusinesses) ?? [:]
        let changed = configServedRepos != nextConfigServed
            || repos != nextRepos
            || repoBusinesses != nextRepoBusinesses
            || configBusinesses != businesses
        configServedRepos = nextConfigServed
        repos = nextRepos
        repoBusinesses = nextRepoBusinesses
        configBusinesses = businesses
        helper = data.flatMap { loadHelperSetup($0, added: added) }
        if changed { servedReposVersion &+= 1 }
    }

    func trelloAccess() async throws -> (reader: TrelloReader, writer: TrelloWriter) {
        if let access { return access }
        struct Config: Decodable { struct K: Decodable { var service: String }; var boardId: String; var keychain: K }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")), let c = try? JSONDecoder().decode(Config.self, from: data) else {
            throw Problem(description: String(localized: "config.json could not be read", table: "AppMessages", bundle: .cherry))
        }
        // On Cherry Flow the requests go to CherryAgent's socket without the Trello key, which is not needed or read.
        if case .cherry = store { return (TrelloReader(boardID: c.boardId, key: "", token: ""), TrelloWriter(key: "", token: "")) }
        guard !BoardPerf.active else { throw CancellationError() }
        let key = try await Keychain.read(service: c.keychain.service, account: "trello-key")
        let token = try await Keychain.read(service: c.keychain.service, account: "trello-token")
        return (TrelloReader(boardID: c.boardId, key: key, token: token), TrelloWriter(key: key, token: token))
    }

    typealias BoardRequest = (URLRequest, CardStore) async -> (status: Int?, data: Data)

    @discardableResult func readBoardAndActivity(initial: Bool, includeT3: Bool, load: BoardRequest = Web.load) async -> Bool {
        boardReadVersion += 1
        let version = boardReadVersion
        let activityDue = includeT3 && now >= nextT3
        if initial { initialReadsPending = true }
        if now >= nextTrello { await readTrello(initial: initial, activityDue: activityDue, load: load) }
        guard currentBoardRead(version) else { return false }
        if activityDue { await readT3(initialVersion: initial ? version : nil) }
        guard currentBoardRead(version) else { return false }
        if initial, trello.value != nil {
            await publishInitialBoard(version: version, complete: true)
        } else {
            initialReadsPending = false
            rebuild()
        }
        return currentBoardRead(version)
    }

    private func invalidateBoardReads() {
        boardReadVersion += 1
        access = nil
    }

    private func clearInitialBoard() {
        trello = Source(); trelloStore = nil; trelloBoard = nil; trelloBoardCanonical = nil
        readBegun = nil; readFolder = nil; lists = [:]
        snapshot = BoardSnapshot(); snapshotStore = nil; boardReadBegun = nil; snapshotFolder = nil
        replaceBoardProjection(with: snapshot)
        loaded = false; boardCards = []; verdictsTried = [:]
        boardRefresh = BoardRefresh()
        boardFeatureRefresh = BoardFeatureRefresh()
        nextTrello = .distantPast; schedule = PollSchedule()
    }

    private func currentBoardRead(_ version: Int) -> Bool {
        !Task.isCancelled && version == boardReadVersion
    }

    private func decodeBoardForPoll(_ data: Data, store: CardStore, initial: Bool) async throws -> BoardListRead {
        if initial { return try await Task.detached { try decodeBoardLists(data) }.value }
        return try BoardListRead(lists: decodeLists(data), boardID: boardIdOfLists(data), listIDs: store == .trello ? [:] : listIDs(data))
    }

    private func readTrello(initial: Bool, activityDue: Bool, load: BoardRequest) async {
        var status = 0
        let from = folder, fromStore = store, begun = Date()
        let version = boardReadVersion
        let detailSource = detailSource
        var needsPostSaveRefresh = false
        trelloBegun = begun
        do {
            let found = try await trelloAccess(), reader = found.reader
            guard currentBoardRead(version), detailSource == self.detailSource else { return }
            access = found
            let readSeq = boardWriteSeq
            let board = await load(reader.board(), fromStore)
            guard currentBoardRead(version), detailSource == self.detailSource else { return }
            status = board.status ?? 0
            if status == 401 { access = nil } // read the key and token again next time
            guard status == 200 else { throw Problem(description: board.status.map { String(localized: "\(storeName) answered with error \($0)", table: "AppMessages", bundle: .cherry) } ?? String(localized: "\(storeName) did not answer", table: "AppMessages", bundle: .cherry)) }
            let decoded = try await decodeBoardForPoll(board.data, store: fromStore, initial: initial)
            guard currentBoardRead(version), detailSource == self.detailSource else { return }
            BoardPerf.record("board-read")
            let canonicalBoard = decoded.boardID
            let readOrigin = CardRelationsOrigin(folder: from, store: fromStore, trelloStore: fromStore, boardID: reader.boardID, canonicalBoardID: canonicalBoard, sample: sample)
            let reconciled = reconcileBoardRead(lists: decoded.lists, readSeq: readSeq, origin: readOrigin, saved: &savedCardDescriptions)
            let lists = reconciled.lists
            needsPostSaveRefresh = reconciled.hadPendingNewerWrites
            if case .cherry = fromStore { self.lists = decoded.listIDs }
            receiveBoard(lists, origin: readOrigin, begun: begun)
            let commentSource = self.detailSource
            let stillFollowing = sent.filter { $0.value.pickedAt.map { $0 >= begun } ?? true } // the board now shows where those went
            if stillFollowing != sent { sent = stillFollowing }
            let waiting = lists.filter { ListKind(listName: $0.name) == .needsYou }.flatMap(\.cards)
                .filter { needsComments(card: $0, fetched: commentsSeen) }
            unread = Set(waiting.map(\.id))
            if initial, !loaded, !waiting.isEmpty || activityDue {
                await publishInitialBoard(version: version, complete: false)
                guard currentBoardRead(version), commentSource == self.detailSource else { return }
            }
            if case .cherry = fromStore, !sample {
                resolveUnknownBoardDependencies(in: lists, origin: readOrigin, atLaunch: initial)
            }
            status = await readComments(waiting, with: reader, store: fromStore, version: version, source: commentSource, load: load)
            guard currentBoardRead(version), commentSource == self.detailSource else { return }
            if !unread.isEmpty { trello.problem = String(localized: "\(unread.count) questions could not be read", table: "AppMessages", bundle: .cherry) }
        } catch {
            guard currentBoardRead(version), detailSource == self.detailSource else { return }
            trello = refreshed(trello, at: now) { throw error }
        }
        lastTrello = Date()
        nextTrello = lastTrello.addingTimeInterval(schedule.next(visible: windowVisible, lastStatus: status))
        if needsPostSaveRefresh { hurryTrello() }
    }

    /// Installs the accepted lists and their identity before the snapshot is rebuilt.
    func receiveBoard(_ lists: [TrelloList], origin: CardRelationsOrigin, begun: Date) {
        if origin != currentCardRelationsOrigin { resetCardDetails() }
        trello = Source(value: lists, lastGood: now)
        trelloBoard = origin.boardID
        trelloBoardCanonical = origin.canonicalBoardID
        trelloStore = origin.store
        let from = origin.folder
        readBegun = begun; readFolder = from
    }

    /// Only for cards that wait for the user, and only when something changed on them.
    private func readComments(_ waiting: [TrelloCard], with reader: TrelloReader, store: CardStore, version: Int, source: UUID, load: BoardRequest) async -> Int {
        var worst = 200
        for card in waiting {
            guard currentBoardRead(version), source == detailSource else { return worst }
            let r = await load(reader.comments(card: card.id), store)
            guard currentBoardRead(version), source == detailSource else { return worst }
            if r.status == 429 { return 429 }
            if r.status == 200, let found = try? decodeComments(r.data) {
                comments[card.id] = found; commentsSeen[card.id] = card.lastActivity; unread.remove(card.id)
            } else { worst = r.status == 200 ? worst : r.status ?? 0 }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return worst
    }

    private func readT3(initialVersion: Int? = nil) async {
        t3ReadVersion += 1
        let version = t3ReadVersion, boardVersion = boardReadVersion, startedAt = now
        func current() -> Bool { version == t3ReadVersion && currentBoardRead(initialVersion ?? boardVersion) }
        if initialVersion == nil { nextT3 = startedAt.addingTimeInterval(30) }
        defer {
            if initialVersion != nil, current() { nextT3 = startedAt.addingTimeInterval(30) }
        }
        let native = await readNativeActivity()
        guard current() else { return }
        guard needsLegacyT3 else { t3 = Source(value: native); return }
        guard var legacy = await readLegacyT3(whileCurrent: current), current() else { return }
        legacy.value = mergedActivity(t3: legacy.value, native: native)
        t3 = legacy
    }

    private func readLegacyT3(whileCurrent current: () -> Bool) async -> Source<T3Activity>? {
        if t3Token == nil {
            let found = try? await Keychain.read(service: "cherry-flow", account: "t3-token")
            guard current() else { return nil }
            if t3Token == nil { t3Token = found }
        }
        let lastGood = t3.lastGood
        guard let token = t3Token else {
            return Source(lastGood: lastGood, problem: String(localized: "Connect T3 in Settings to see stuck tasks", table: "AppMessages", bundle: .cherry))
        }
        guard let runtime = T3.runtime(), let base = try? t3BaseURL(runtimeJSON: runtime) else {
            return Source(lastGood: lastGood, problem: t3Problem(status: nil))
        }
        let r = await Web.load(t3ShellRequest(base: base, token: token))
        guard current() else { return nil }
        // Old activity would make every running task look stuck, so a failed read clears it.
        if r.status == 401 || r.status == 403 { t3Token = nil }
        if let problem = t3Problem(status: r.status) { return Source(lastGood: lastGood, problem: problem) }
        do { return Source(value: try decodeShell(r.data), lastGood: now) }
        catch T3SelfTest.missing(let field) {
            return Source(lastGood: lastGood, problem: String(localized: "This T3 version is not supported yet (no \(field))", table: "AppMessages", bundle: .cherry))
        } catch {
            return Source(lastGood: lastGood, problem: String(localized: "This T3 version is not supported yet", table: "AppMessages", bundle: .cherry))
        }
    }

    /// The card shows only the start of a review. The rest is in the reviewer's thread. True if something new was found.
    private func readReviews(initialVersion: Int?) async -> Bool {
        let version = initialVersion ?? boardReadVersion
        let wanted = Set(snapshot.decisions.filter { $0.kind == .reviewFailed }.compactMap { $0.card.flatMap { files.value?.cards[$0.id]?.verifier } })
        verdicts = verdicts.filter { wanted.contains($0.key) }
        verdictsTried = verdictsTried.filter { wanted.contains($0.key) }
        var found = false
        for thread in wanted where verdicts[thread] == nil && now.timeIntervalSince(verdictsTried[thread] ?? .distantPast) > 120 {
            let text = await readReviewVerdict(thread)
            guard currentBoardRead(version) else { return false }
            if let text { verdicts[thread] = text; found = true }
        }
        return found
    }

    private func readReviewVerdict(_ thread: String) async -> String? {
        if thread.hasPrefix("cf-") {
            verdictsTried[thread] = now
            guard let data = await readNativeSession("/agent/sessions/\(thread)/last?assistant=1") else { return nil }
            return nativeVerdict(lastJSON: data)
        }
        guard needsLegacyT3, t3.lastGood != nil, t3.problem == nil, let token = t3Token,
              let runtime = T3.runtime(), let base = try? t3BaseURL(runtimeJSON: runtime) else { return nil }
        verdictsTried[thread] = now
        let r = await Web.load(t3ThreadRequest(base: base, token: token, thread: thread))
        guard r.status == 200 else { return nil }
        let data = r.data // a whole thread can be large, so it is not read on the main thread
        return await Task.detached { decodeFailedVerdict(data) }.value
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

    private var windowVisible: Bool { NSApp?.windows.contains { $0.canBecomeMain && $0.isVisible && $0.occlusionState.contains(.visible) } ?? false }

    // MARK: Meaning

    private var boardRefreshInputs: BoardRefreshInputs {
        BoardRefreshInputs(lists: trello.value ?? [], dispatcher: files.value ?? DispatcherData(), activity: t3.value,
                           comments: comments, unread: unread, repos: repos, features: book.features,
                           resolved: resolvedKnownCardReferences(for: currentCardRelationsOrigin), verdicts: verdicts)
    }

    private func publishInitialBoard(version: Int, complete: Bool) async {
        guard trello.value != nil else { return }
        let inputs = boardRefreshInputs, at = now, refresh = boardRefresh
        let (updated, presentation) = await Task.detached(priority: .userInitiated) {
            var updated = refresh
            let presentation = updated.refresh(inputs, now: at)
            return (updated, presentation)
        }.value
        guard currentBoardRead(version) else { return }
        initialReadsPending = !complete
        guard now == at, boardRefreshInputs == inputs else { rebuild(); return }
        boardRefresh = updated
        if let presentation { publishBoard(presentation) }
        finishBoardRefresh()
    }

    func rebuild() {
        if let presentation = boardRefresh.refresh(boardRefreshInputs, now: now) {
            publishBoard(presentation)
        }
        finishBoardRefresh()
    }

    private func finishBoardRefresh() {
        if (sample || (readFolder == folder && trelloStore == store)), detailSnapshotSource != detailSource {
            openTask = nil
            detailSnapshotSource = detailSource
        }
        snapshotStore = trelloStore; boardReadBegun = readBegun; snapshotFolder = readFolder
        let hasBoard = trello.value != nil
        if loaded != hasBoard { loaded = hasBoard }
        if !initialReadsPending {
            reconcileDeliveries()
            runDueReleases() // CF-412
            runDueRefactors() // CF-470
            runDueLintSetups() // CF-472
            runDueLintReads() // CF-474
        }
        refreshCredentialWaits() // CF-308
    }

    func selectProject(_ project: String?) {
        selectBoard(project: project, topic: nil)
        if openTask != nil { openTask = nil }
        if BoardPerf.active { BoardPerf.record("project-selected|\(project ?? "")") }
    }

    private func selectBoard(project: String?, topic: String?) {
        guard project != self.project || topic != self.topic else { return }
        boardSelection = boardProjection.selection(project: project, topic: topic)
    }

    private func publishBoard(_ presentation: BoardPresentation) {
        let next = presentation.snapshot
        if next.tasks != snapshot.tasks {
            invalidateCardRelationsIndex()
            var index: [String: Int] = [:]
            let before = colors
            for (project, tasks) in Dictionary(grouping: next.tasks, by: \.project) { colors.release(project: project, live: Set(tasks.compactMap(\.topic))) }
            for task in next.tasks {
                if let topic = task.topic { index[task.project + "\n" + topic] = colors.color(project: task.project, topic: topic) }
            }
            if colors != before, !sample { saveColors() }
            if colorIndex != index { colorIndex = index }
            replaceBoardProjection(with: next)
        }
        if reviews != presentation.failedReviews { reviews = presentation.failedReviews }
        if cycles != presentation.cycles { cycles = presentation.cycles }
        if reviewLoad != presentation.reviewLoad { reviewLoad = presentation.reviewLoad }
        if snapshot != next { snapshot = next }
    }

    private func replaceBoardProjection(with snapshot: BoardSnapshot) {
        let projection = BoardProjection(snapshot: snapshot)
        boardProjection = projection
        boardSelection = projection.refreshing(boardSelection)
    }

    private func saveColors() {
        try? FileManager.default.createDirectory(at: colorsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(colors).write(to: colorsFile, options: .atomic)
    }

    func topicColor(_ project: String, _ topic: String) -> Int { colorIndex[project + "\n" + topic] ?? 0 }
    var cycle: CycleTime? { cycles[project ?? ""] }
    /// What still needs an answer, in every project.
    var allDecisions: [Decision] {
        // CF-308: a credential wait stays while the name is missing, whatever answer to an older question is still on its way.
        menuDecisions + credentialWaits16.filter { w in !snapshot.decisions.contains { $0.card?.id == w.card?.id } }
    }
    /// The dispatcher's open questions, which the menu bar shows: credential waits show on the Decisions screen only (CF-308).
    var menuDecisions: [Decision] {
        let shown = withoutSentBack(snapshot.decisions, ledger: sendBack15.ledger) // CF-287: an approval sent back leaves Needs you
        let ready = followsSendBacks
            ? withPendingApprovals(shown, offered:
                questionCheckedDecisions(
                    conflictCheckedDecisions(shown, cards: files.value?.cards ?? [:], verified: sendBack15.ledger.verifiedApprovals,
                                             help: sendBack15.ledger.conflictHelp, baseHeads: sendBack15.ledger.baseHeads, now: now, board: "\(store)"),
                    cards: files.value?.cards ?? [:], ledger: sendBack15.ledger, now: now, board: "\(store)"))
            : shown // CF-494: unverified/stale approvals show as being checked, unresolved conflicts as help requests
        return ready.filter { d in !(d.card.map { answered($0.id) && !settling.contains($0.id) } ?? false) }
    }
    var decisions: [Decision] { allDecisions.filter { project == nil || $0.card?.project == project } }
    var decisionGroups: [DecisionGroup] { groups(decisions) }
    /// An answer for this card is on its way, or with the dispatcher.
    /// CF-312: the card was marked delivered, so its answer is no longer followed.
    func forgetAnswer(_ card: String) { sent[card] = nil }
    func answered(_ card: String) -> Bool { sent[card] != nil || outbox.items.contains { $0.id == card } }
    var currentDecision: Decision? { decisions.first { $0.card?.id == pickedDecision } ?? decisions.first }
    func task(_ id: String?) -> TaskItem? {
        guard let id else { return nil }
        return snapshot.tasks.first { $0.id == id }
    }

    var panelTask: TaskItem? {
        guard let openTask, detailSource == detailSnapshotSource else { return nil }
        return task(openTask)
    }

    /// One line per source that is missing or out of date.
    var problems: [String] {
        func line(_ name: String, _ problem: String?, _ good: Date?) -> String? {
            problem.map { p in good.map { String(localized: "\(name): \(p). Last read \($0.formatted(date: .omitted, time: .shortened))", table: "AppMessages", bundle: .cherry) } ?? "\(name): \(p)" }
        }
        return warnings + [cliLink16, line(String(localized: "Dispatcher", table: "AppMessages", bundle: .cherry), files.problem, files.lastGood), line(storeName, trello.problem, trello.lastGood), needsLegacyT3 ? line("T3", t3.problem, t3.lastGood) : nil].compactMap { $0 }
    }

    // MARK: Asking the helper

    private func repo(of decision: Decision) -> String? {
        guard let card = decision.card else { return nil }
        return card.repo ?? trelloCard(card.id).flatMap { repoLine($0.desc) }
    }
    func trelloCard(_ id: String) -> TrelloCard? { cardsByID[id] }

    func canAsk(_ decision: Decision) -> Bool { decision.ask != nil && (sample || repo(of: decision).map { helper?.repos[$0] != nil } == true) }

    /// What the app knows about a decision from its own data, shown beside the brief.
    func facts(for decision: Decision) -> DecisionFacts { decisionFacts(decision, deliverables: book.deliverables, repo: repo(of: decision)) }
    /// The choices as the screen shows them. The brief explains these and only these.
    func optionLabels(of decision: Decision) -> [String] { CherryCore.optionLabels(decision) }

    private func helperContext(_ decision: Decision, _ helper: HelperSetup) -> HelperContext? {
        guard let card = decision.card, let ask = decision.ask, let repo = repo(of: decision) else { return nil }
        return HelperContext(title: card.title, link: card.shortLink, desc: trelloCard(card.id)?.desc ?? "", ask: ask.text, repo: repo, folder: helper.repos[repo]?.folder, pr: card.pr,
                             comments: comments[card.id] ?? [], review: files.value?.cards[card.id]?.verifier.flatMap { verdicts[$0] })
    }

    /// Changes when the decisions to brief change: the one on screen, or the next one in the queue.
    func briefKey(_ decision: Decision) -> String {
        let queue = decisions
        return toBrief(queue.compactMap { $0.card?.id }, current: decision.card?.id).compactMap { id in queue.first { $0.card?.id == id }.map(choiceKey) }.joined(separator: " ")
    }

    /// Briefs the decision on screen and the next one in the queue, never more.
    func briefAround(_ decision: Decision) {
        let queue = decisions
        for id in toBrief(queue.compactMap { $0.card?.id }, current: decision.card?.id) {
            if let d = queue.first(where: { $0.card?.id == id }) { brief(d) }
        }
    }

    /// Starts the decision's helper thread with a brief: the decision retold, written as its first turn. Once per decision.
    func brief(_ decision: Decision) {
        let key = choiceKey(decision)
        guard shouldBrief(canAsk: canAsk(decision), talk: talks[key], hasThread: !sample && helperThreads.thread(decision) != nil, starting: briefsStarting.contains(key)) else { return }
        briefsStarting.insert(key)
        talks[key] = HelperTalk(briefing: true)
        Task {
            defer { briefsStarting.remove(key) }
            if sample {
                try? await Task.sleep(for: .seconds(2))
                talks[key] = HelperTalk(brief: SampleTalk.brief(decision, options: optionLabels(of: decision)))
                return
            }
            do {
                guard let helper, let context = helperContext(decision, helper), let repo = repo(of: decision), let card = decision.card else { throw Problem(description: String(localized: "The dispatcher folder could not be read", table: "AppMessages", bundle: .cherry)) }
                guard let node = Node.find(dispatcher: folder) else { throw Problem(description: String(localized: "The node command was not found", table: "AppMessages", bundle: .cherry)) }
                let prompt = briefPrompt(context, facts: facts(for: decision), options: optionLabels(of: decision), language: .app)
                // Haiku at low effort, for speed. A T3 that refuses the effort setting gets the same request without it.
                var provider: String?
                let said: String
                do { said = try await withAppPick(.brief, repo: repo, project: card.project) { pick in
                    provider = pick?.provider
                    return try await node.run(prompt: prompt) { briefStart(helper, repo: repo, link: card.shortLink, promptFile: $0, pick: pick) ?? [] }
                } } catch where !isQuotaProblem("\(error)") {
                    said = try await withAppPick(.brief, repo: repo, project: card.project) { pick in
                        provider = pick?.provider
                        return try await node.run(prompt: prompt) { briefStart(helper, repo: repo, link: card.shortLink, promptFile: $0, effort: nil, pick: pick) ?? [] }
                    }
                }
                guard let thread = startedThread(said) else { throw Problem(description: String(localized: "T3 did not name the new thread", table: "AppMessages", bundle: .cherry)) }
                helperThreads.set(decision, thread: thread, provider: provider ?? "claudeAgent")
                saveTalks()
                await followTalk(decision, atLeast: 0)
            } catch {
                // He can still ask a question, which starts a thread of its own.
                var now = talks[key] ?? HelperTalk()
                now.briefing = false
                now.problem = String(localized: "The helper could not explain this: \(String(describing: error))", table: "AppMessages", bundle: .cherry)
                talks[key] = now
            }
        }
    }

    func retryHelper(about decision: Decision) {
        let key = choiceKey(decision)
        guard let talk = talks[key], talk.problem != nil, let failed = talk.turns.last, failed.answer == nil else { return }
        let preset = PresetTurn.shown(presetAsked[key], at: talk.turns.count - 1)
        askHelper(failed.question, preset: preset, about: decision, replacingFailed: true)
    }

    /// Starts or continues the conversation about this decision. It never touches the card or the builder.
    func askHelper(_ question: String, preset: Int? = nil, about decision: Decision, replacingFailed: Bool = false) {
        let key = choiceKey(decision), original = talks[key] ?? HelperTalk()
        guard canAsk(decision), mayAsk(talks[key], briefStarting: briefsStarting.contains(key)) else { return }
        talkDrafts[key] = nil
        var before = original
        if replacingFailed || original.hitQuotaLimit, let last = before.turns.last, last.answer == nil { before.turns.removeLast() }
        let oldPreset = presetAsked[key]
        var asking = before
        asking.turns.append(.init(question: question))
        asking.working = true
        asking.problem = nil
        talks[key] = asking
        presetAsked[key] = PresetTurn.asking(presetAsked[key], turn: before.turns.count, preset: preset)
        Task {
            if sample {
                try? await Task.sleep(for: .seconds(1.5))
                var answered = before
                answered.turns.append(SampleTalk.answer(question))
                answered.problem = nil
                talks[key] = answered
                return
            }
            do {
                try await sendDecisionQuestion(question, about: decision, before: before, fresh: replacingFailed)
            } catch {
                // It may have started after all. Asking again is the user's choice.
                var failed = original
                presetAsked[key] = oldPreset
                failed.problem = String(localized: "The question could not be sent: \(String(describing: error))", table: "AppMessages", bundle: .cherry)
                talks[key] = failed
                talkDrafts[key] = question
            }
        }
    }

    private func sendDecisionQuestion(_ question: String, about decision: Decision, before: HelperTalk, fresh: Bool) async throws {
        guard let helper, let card = decision.card, let repo = repo(of: decision), let context = helperContext(decision, helper) else {
            throw Problem(description: String(localized: "The dispatcher folder could not be read", table: "AppMessages", bundle: .cherry))
        }
        guard let node = Node.find(dispatcher: folder) else {
            throw Problem(description: String(localized: "The node command was not found", table: "AppMessages", bundle: .cherry))
        }
        let key = choiceKey(decision), project = step9(card.project)
        let oldProvider = helperThreads.provider(decision)
            ?? modelPick(.question, settings: appSettings, project: project, repo: repo)?.provider ?? "claudeAgent"
        let history = HelperHistory(before)
        let previous = helperThreads.thread(decision)

        func attempt(thread: String?, pick: ModelPick?) async throws -> String? {
            let provider = thread == nil ? (pick?.provider ?? "claudeAgent") : oldProvider
            let expected: Int
            do {
                if let thread {
                    _ = try await node.run(prompt: helperFollowUp(question, language: .app)) { helperSend(helper, thread: thread, promptFile: $0) }
                    expected = before.turns.count + 1
                } else {
                    let prompt = helperPrompt(context, question: question, language: .app, history: history)
                    let said = try await node.run(prompt: prompt) { helperStart(helper, repo: repo, link: card.shortLink, promptFile: $0, pick: pick) ?? [] }
                    guard let new = startedThread(said) else { throw Problem(description: String(localized: "T3 did not name the new thread", table: "AppMessages", bundle: .cherry)) }
                    helperThreads.set(decision, thread: new, provider: provider, history: history)
                    if saveTalks(), let previous, previous != new { settleHelper(previous) }
                    expected = history.turnCount + 1
                }
            } catch where isQuotaProblem("\(error)") { return provider }
            await followTalk(decision, atLeast: expected)
            return talks[key]?.hitQuotaLimit == true ? provider : nil
        }

        if before.hitQuotaLimit { markAppProviderDepleted(oldProvider) }
        let backup = before.hitQuotaLimit ? availableAppBackup(.question, after: oldProvider, project: project) : nil
        let thread = fresh || before.hitQuotaLimit ? nil : previous
        let pick = backup ?? appPick(.question, repo: repo, project: card.project)
        guard let depleted = try await attempt(thread: thread, pick: pick) else { return }
        markAppProviderDepleted(depleted)
        if backup == nil, let next = availableAppBackup(.question, after: depleted, project: project) {
            talks[key] = history.followed(by: HelperTalk(turns: [.init(question: question)], working: true), options: optionLabels(of: decision))
            if let final = try await attempt(thread: nil, pick: next) { markAppProviderDepleted(final) }
        }
        if talks[key]?.working == true { throw FeatureQuotaLimit(provider: depleted) }
    }

    /// For a conversation from before a restart.
    /// Also reads a thread again whose reading gave up. Until it is read, nothing else is asked, so no question is lost.
    func openTalk(_ decision: Decision) async {
        let key = choiceKey(decision)
        guard !sample, let thread = helperThreads.thread(decision), shouldFollow(talks[key], hasThread: true, followed: following.contains(thread)) else { return }
        var reading = talks[key] ?? HelperTalk()
        reading.working = true
        reading.problem = nil
        talks[key] = reading
        await followTalk(decision, atLeast: 0)
    }

    /// Reads the thread every few seconds until the helper is done, the brief included. When the reply could not be read as blocks,
    /// asks for one fix in the same thread and keeps reading; never a second one.
    private func followTalk(_ decision: Decision, atLeast turns: Int) async {
        let key = choiceKey(decision), labels = optionLabels(of: decision)
        guard let thread = helperThreads.thread(decision) else { return }
        let history = helperThreads.history(decision)
        // A question sent while the thread is being read raises what the running reader waits for.
        let had = wantTurns[thread]
        if had == nil || turns > had!.count { wantTurns[thread] = (max(turns, had?.count ?? 0), Date()) }
        guard following.insert(thread).inserted else { return }
        defer { following.remove(thread); wantTurns[thread] = nil }
        var misses = 0, fixes = 0
        var begun = Date()
        while helperThreads.thread(decision) == thread {
            if t3Token == nil { t3Token = try? await Keychain.read(service: "cherry-flow", account: "t3-token") }
            var problem = t3Token == nil ? String(localized: "Connect T3 in Settings to see the answer", table: "AppMessages", bundle: .cherry) : String(localized: "T3 is not running", table: "AppMessages", bundle: .cherry)
            if let token = t3Token, let runtime = T3.runtime(), let base = try? t3BaseURL(runtimeJSON: runtime) {
                let r = await Web.load(t3ThreadRequest(base: base, token: token, thread: thread)), data = r.data
                guard helperThreads.thread(decision) == thread else { return }
                if let p = t3Problem(status: r.status) { problem = p }
                else if let talk = await Task.detached(operation: { decodeTalk(data, options: labels) }).value {
                    let want = wantTurns[thread] ?? (turns, begun)
                    let busy = talk.working || talk.briefing
                    // A question or fix that was just sent may not be in the thread yet, and its run may not be listed yet.
                    // After a fix the old reply is still there, so it waits for the run.
                    let early = !talk.hitQuotaLimit && !busy && (!hasSaid(talk) || fixes > 0) && Date().timeIntervalSince(max(begun, want.since)) < 30
                    if talk.turns.count + (history?.turnCount ?? 0) < want.count || talk.fixesAsked < fixes { misses += 1; problem = String(localized: "The question is not in the thread yet", table: "AppMessages", bundle: .cherry) }
                    else if !early {
                        misses = 0
                        if let due = fixToSend(talk, sentHere: fixesSent.contains(thread)), let helper, let node = Node.find(dispatcher: folder) {
                            fixesSent.insert(thread)
                            if (try? await node.run(prompt: fixRequest(due.problems, brief: due.brief), { helperSend(helper, thread: thread, promptFile: $0) })) != nil {
                                // Shown as still working until the fixed reply is in.
                                var fixing = talk
                                if due.brief { fixing.briefing = true } else { fixing.working = true }
                                talks[key] = history?.followed(by: fixing, options: labels) ?? fixing
                                fixes = talk.fixesAsked + 1
                                begun = Date()
                                try? await Task.sleep(for: .seconds(3))
                                continue
                            }
                        }
                        talks[key] = history?.followed(by: talk, options: labels) ?? talk
                        if !busy { return }
                    }
                    if misses < 10 { try? await Task.sleep(for: .seconds(3)); continue }
                } else { problem = String(localized: "This T3 version is not supported yet", table: "AppMessages", bundle: .cherry) }
            }
            misses += 1
            if misses >= 10 {
                var failed = talks[key] ?? HelperTalk()
                failed.working = false; failed.briefing = false
                failed.problem = String(localized: "The answer could not be read. \(problem).", table: "AppMessages", bundle: .cherry)
                talks[key] = failed
                return
            }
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
        let board = store, helper = helper, dispatcher = folder
        Task {
            for thread in ended {
                let commands = AppThreadCommands(thread: thread, store: board, helper: helper, dispatcher: dispatcher)
                do {
                    _ = try await threadAction(.settle, thread: thread, native: commands.native, runner: commands.runner, t3: commands.t3)
                } catch {
                    if threadEngine(thread) == .native, store == board { say(String(describing: error)) }
                }
            }
        }
    }

    @discardableResult private func saveTalks() -> Bool {
        let files = FileManager.default
        let temp = helperFile.deletingLastPathComponent().appendingPathComponent(".conversations-\(UUID().uuidString)")
        guard let data = try? JSONEncoder().encode(helperThreads),
              files.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        defer { try? files.removeItem(at: temp) }
        do {
            if files.fileExists(atPath: helperFile.path) {
                _ = try files.replaceItemAt(helperFile, withItemAt: temp, options: .usingNewMetadataOnly)
            } else {
                try files.moveItem(at: temp, to: helperFile)
            }
            return true
        } catch { return false }
    }

    // MARK: Deliverables

    private func bookFile(_ board: String) -> URL { AppModel.support.appendingPathComponent("deliverables-\(board.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }).json") }

    /// Each board has its own file. One that can't be understood is put aside, because it holds what the user wrote.
    private func openBook(_ board: String) {
        book = DeliverableBook(); bookBoard = nil; boardCards = []; jobProblems = [:]; followedJobs = []
        boardFeatureRefresh = BoardFeatureRefresh()
        let file = bookFile(board), files = FileManager.default
        if files.fileExists(atPath: file.path) {
            do {
                let data = try Data(contentsOf: file)
                if let saved = try? JSONDecoder().decode(DeliverableBook.self, from: data) { book = saved } else {
                    let aside = file.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
                    try files.moveItem(at: file, to: aside)
                    troubles.append(AnswerTrouble(title: String(localized: "Deliverables", table: "AppMessages", bundle: .cherry), message: String(localized: "The saved deliverables could not be understood. The file was kept as \(aside.lastPathComponent).", table: "AppMessages", bundle: .cherry), card: ""))
                }
            } catch {
                troubles.append(AnswerTrouble(title: String(localized: "Deliverables", table: "AppMessages", bundle: .cherry), message: String(localized: "The saved deliverables could not be opened, so changes to them are not kept: \(error.localizedDescription)", table: "AppMessages", bundle: .cherry), card: ""))
                return
            }
        }
        bookBoard = board
        openFeatureDrafts(board)
    }

    /// Changes to the book go through here, so that none is forgotten on disk.
    func edit(_ change: (inout DeliverableBook) -> Void) {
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
            if !bookSaveFailed { troubles.append(AnswerTrouble(title: String(localized: "Deliverables", table: "AppMessages", bundle: .cherry), message: String(localized: "Your changes could not be saved: \(error.localizedDescription)", table: "AppMessages", bundle: .cherry), card: "")) }
            bookSaveFailed = true
        }
    }

    /// The board, the dispatcher's files and the saved deliverables are all read, and belong together.
    var canEditDeliverables: Bool { trello.value != nil && files.value != nil && (sample || (files.problem == nil && bookBoard != nil && trelloBoard == bookBoard && trelloStore == store)) }

    /// The board as deliverables see it, or nil if it can't be trusted right now.
    private var trustedBoard: [FeatureCard]? {
        guard canEditDeliverables, let lists = trello.value, let data = files.value else { return nil }
        return featureCards(lists, dispatcher: data, repos: repos, features: book.features)
    }

    private func followInitialDeliverables(version: Int) async {
        guard canEditDeliverables, let lists = trello.value, let data = files.value else { return }
        let repos = repos, features = book.features, writes = boardWriteSeq, refresh = boardFeatureRefresh
        let (updated, cards) = await Task.detached(priority: .userInitiated) {
            var updated = refresh
            let cards = updated.refresh(lists: lists, dispatcher: data, repos: repos, features: features)
            return (updated, cards)
        }.value
        guard currentBoardRead(version), canEditDeliverables else { return }
        if self.repos == repos, book.features == features, boardWriteSeq == writes,
           files.value?.cards == data.cards, trello.value == lists {
            boardFeatureRefresh = updated
            if let cards, cards != boardCards { boardCards = cards }
        }
        followDeliverables()
    }

    private func followDeliverables() {
        guard canEditDeliverables, let lists = trello.value, let data = files.value else {
            boardFeatureRefresh = BoardFeatureRefresh()
            return
        }
        if let updated = boardFeatureRefresh.refresh(lists: lists, dispatcher: data, repos: repos, features: book.features), updated != boardCards {
            boardCards = updated
        }
        let cards = boardCards
        unhideProjects(cards)
        var ready: [Deliverable] = []
        let acceptedBefore = Set(book.deliverables.filter { $0.acceptedAt != nil }.map(\.id))
        edit { ready = $0.look(cards, dispatcher: data) }
        // Step 13: accepted on a card counts as shipped too, with its line in the decisions log.
        for d in book.deliverables where d.acceptedAt != nil && !acceptedBefore.contains(d.id) && !d.stages.isEmpty {
            vaultAdd(inFeatureLanguage(d.outputLanguage, translations: Localization.coreTextHook(for: d.outputLanguage)) { acceptEvent(d, at: d.acceptedAt ?? Date(), settings: projectBook.projects[d.project]) })
        }
        keepStageNotes()
        for d in featureDrafts.active where d.phase == .created { saveCreatedFeature(d.id) }
        for d in ready { notifier?.show(deliverableAlert(d, settings: projectBook.projects[d.project])) }
        for d in book.deliverables where d.needsRestart { restartStages(d.id) }
        for d in book.deliverables {
            if let job = d.job { follow(job, of: d.id) }
            else if d.status == .ready, !d.finishTried, d.url == nil || d.steps.isEmpty { askToFinish(d.id) }
        }
        followTests() // step 12: results follow the pins, wording and suggested scenarios start in the background
        followSinglePRs() // CF-277: a done task opens or updates its repo's single PR
        followSendBacks() // CF-287: send-backs to the builder, followed until the dispatcher shows them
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
    func accept(_ id: String) {
        if book.deliverables.first(where: { $0.id == id })?.awaiting != nil { approveStage(id); return }
        edit { $0.accept(id, now: Date()) }; notifier?.remove(["deliverable-\(id)"]); recordCalibration(id)
    }
    func reopen(_ id: String) { edit { $0.reopen(id) }; followDeliverables() }
    func confirmSuggestions(_ id: String) { edit { $0.change(id) { $0.suggested = [] } } }
    /// True when the complaint was saved here (without stages). A stage's reject is sent on its own and counts as false.
    @discardableResult func complain(_ id: String, _ text: String) -> Bool {
        if book.deliverables.first(where: { $0.id == id })?.awaiting != nil { rejectStage(id, text); return false }
        var saved = false
        edit { saved = $0.complain(id, text) }
        guard saved else {
            copy(text)
            say(String(localized: "Not saved: a card joined this feature, so it is not ready any more. Your text is on the clipboard.", table: "AppMessages", bundle: .cherry))
            return false
        }
        notifier?.remove(["deliverable-\(id)"])
        askForFix(id)
        return true
    }

    /// Nil goes back to what Trello says. Trello itself is not changed.
    func setFeature(_ feature: String?, of card: String) {
        guard sample || bookBoard != nil else { say(String(localized: "The board has not been read yet", table: "AppMessages", bundle: .cherry)); return }
        edit { $0.setFeature(feature, card: card) }
        rebuild()
        followDeliverables()
    }
    func hasOwnFeature(_ card: String) -> Bool { book.features[card] != nil }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        say(String(localized: "Copied", table: "AppMessages", bundle: .cherry))
    }

    // MARK: Helpers for deliverables

    func helperCards(_ project: String, _ feature: String) -> [HelperCard] {
        let wanted = Set(boardCards.of(project: project, feature: feature).map(\.id))
        return (trello.value ?? []).flatMap { l in l.cards.filter { wanted.contains($0.id) }.map { HelperCard(id: $0.id, shortLink: $0.shortLink, title: $0.name, list: l.name, desc: $0.desc) } }
    }

    /// The text for a new one, from the feature's cards.
    func suggestDeliverable(project: String, feature: String) async throws -> DeliverableSuggestion {
        let cards = helperCards(project, feature)
        guard !cards.isEmpty else { throw Problem(description: String(localized: "No card has this feature yet", table: "AppMessages", bundle: .cherry)) }
        if sample { try? await Task.sleep(for: .seconds(1.5)); return DeliverableSuggestion(name: feature, promise: "This is the sample board, so no agent was started.", steps: "1. On your own board a helper writes the steps.", link: "https://example.com", rollout: cards.first?.id) }
        let thread = try await startHelper(draftPrompt(project: project, feature: feature, cards: cards, language: .app), cards: cards, title: feature)
        defer { settleHelper(thread) }
        let found = parseSuggestion(try await answer(in: thread), cards: cards)
        guard found != DeliverableSuggestion() else { throw Problem(description: String(localized: "The helper found nothing to suggest", table: "AppMessages", bundle: .cherry)) }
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
            return finishPrompt(d, cards: cards, comments: said, language: d.outputLanguage)
        }
    }

    /// Writes the card that fixes what the user reported.
    func askForFix(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }), let problem = d.complaint?.text else { return }
        let cards = helperCards(d.project, d.feature)
        startJob(.fix, d, cards) { fixPrompt(d, problem: problem, cards: cards, language: d.outputLanguage) }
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
            } catch { jobProblems[d.id] = String(localized: "The helper could not be started: \(String(describing: error))", table: "AppMessages", bundle: .cherry) }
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
        if kind == .fix ? fix == nil && d.complaint != nil : found == DeliverableSuggestion() { jobProblems[id] = kind == .fix ? String(localized: "The helper did not write a card.", table: "AppMessages", bundle: .cherry) : String(localized: "The helper found no link and no steps.", table: "AppMessages", bundle: .cherry) }
        if kind == .fix, let fix, !d.stages.isEmpty { createStageFix(id, fix) }
    }

    func startHelper(_ prompt: String, cards: [HelperCard], title: String) async throws -> String {
        guard let helper else { throw Problem(description: String(localized: "The dispatcher's settings could not be read", table: "AppMessages", bundle: .cherry)) }
        guard let repo = cards.lazy.compactMap({ repoLine($0.desc) }).first(where: { helper.repos[$0] != nil }) else { throw Problem(description: String(localized: "None of its cards names a repo the dispatcher knows", table: "AppMessages", bundle: .cherry)) }
        guard let node = Node.find(dispatcher: folder) else { throw Problem(description: String(localized: "The node command was not found", table: "AppMessages", bundle: .cherry)) }
        let said = try await withAppPick(.question, repo: repo, project: cards.first.map { parseTitle($0.title).project }) { pick in try await node.run(prompt: prompt) { helperStart(helper, repo: repo, link: title, promptFile: $0, pick: pick) ?? [] } }
        guard let thread = startedThread(said) else { throw Problem(description: String(localized: "T3 did not name the new thread", table: "AppMessages", bundle: .cherry)) }
        return thread
    }

    /// Waits for the helper. Gives up after half an hour, or when T3 can't be read for five minutes.
    func answer(in thread: String) async throws -> String {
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
                        if Date().timeIntervalSince(begun) > 30 { throw Problem(description: talk.problem ?? String(localized: "The helper gave no answer.", table: "AppMessages", bundle: .cherry)) } // the run may not be listed at first
                    }
                }
            }
            if Date().timeIntervalSince(lastRead) > 300 { throw Problem(description: String(localized: "The helper's answer could not be read in T3.", table: "AppMessages", bundle: .cherry)) }
            try? await Task.sleep(for: .seconds(4))
        }
        throw Problem(description: String(localized: "The helper took longer than half an hour. Look at it in T3.", table: "AppMessages", bundle: .cherry))
    }

    func settleHelper(_ thread: String) {
        guard let helper, let node = Node.find(dispatcher: folder) else { return }
        Task { _ = try? await node.run([helper.t3ctl, "settle", "--thread", thread]) }
    }

    // MARK: Notifications

    private func startWatching() {
        // Without this macOS slows down an app without a window, and the checks come late.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching the dispatcher")
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.awakeSince = Date() }
        }
        guard !BoardPerf.active else { return }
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
        let wrong = [watcher.dispatcherProblem.map { String(localized: "Dispatcher: \($0)", table: "AppMessages", bundle: .cherry) }, watcher.diskProblem.map { String(localized: "Disk: \($0)", table: "AppMessages", bundle: .cherry) }].compactMap { $0 }
        if wrong != warnings { warnings = wrong }
        if watcher != before { try? JSONEncoder().encode(watcher).write(to: watcherFile, options: .atomic) }
    }

    private func show(_ kind: CherryCore.Alert.Kind, _ card: String?) {
        project = nil
        openTask = nil
        addingProject = false // step 10: Add project… gives way to what was clicked; its draft is kept
        switch kind {
        case .decision: pickedGroup = nil; pickedDecision = card; screen = .decisions
        case .stuck: topic = nil; openTask = card; screen = .board
        case .deliverable: pickedDeliverable = card; screen = .deliverables
        case .dispatcher, .disk: screen = .overview
        case .plan: if let card { openFeatureFlow(card) } // the draft whose plan is ready for review
        }
        showWindow()
    }

    func showWindow() {
        NSApp.setActivationPolicy(.regular) // after a start at login there is no Dock icon
        openMain()
        NSApp.activate()
    }

    func testNotification() { notifier?.show(CherryCore.Alert(id: "test", kind: .dispatcher, title: String(localized: "Notifications work", table: "AppMessages", bundle: .cherry), body: String(localized: "Cherry Flow will tell you when something needs you.", table: "AppMessages", bundle: .cherry))) }
    func checkNotifications() async { if let notifier { notificationProblem = await notifier.problem() } }

    // MARK: Answering

    func choose(_ option: DecisionOption, for decision: Decision) {
        guard let card = decision.card else { return }
        switch option.action {
        case .copyAndOpen(let text): answer(text, typed: false, to: decision)
        case .openPR(let url): open(url)
        case .openCard: open(card.url)
        case .openCredentials(let project): openCredentials(project: project) // CF-308
        }
    }

    /// A card that fails again has other findings, so its earlier ticks mean nothing.
    func choiceKey(_ decision: Decision) -> String { "\(decision.card?.id ?? "")@\(decision.ask?.at.timeIntervalSince1970 ?? 0)" }

    /// Starts the 5 seconds. Nothing leaves this Mac before they are over.
    /// Returns why the answer was not queued, or nil when it was (the chat needs to know which).
    @discardableResult
    func answer(_ text: String, typed: Bool, to decision: Decision) -> String? {
        guard let card = decision.card else { return String(localized: "This decision has no card.", table: "AppMessages", bundle: .cherry) }
        guard let ask = decision.ask else { return String(localized: "This card has no open question.", table: "AppMessages", bundle: .cherry) }
        guard case .yes(let window) = decision.answer else {
            if case .no(let why) = decision.answer { return why }
            return String(localized: "This decision can't be answered here.", table: "AppMessages", bundle: .cherry)
        }
        guard !answered(card.id) else { return String(localized: "An answer for this card is already on its way.", table: "AppMessages", bundle: .cherry) }
        if let busy = deliveryBusy(card.id) { return busy } // CF-312: no reply starts while the card is being marked delivered
        if let problem = answerProblem(text, window) { say(problem); return problem }
        guard outbox.add(card: card.id, title: card.title, text: text, typed: typed, ask: ask, now: Date()) else { return String(localized: "An answer for this card is already on its way.", table: "AppMessages", bundle: .cherry) }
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
        return nil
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
        chatAnswerSettled(card: id, event: .undone)
        settling.remove(id)
        if item.typed { drafts[id] = item.text }
        forward = false
        pickedGroup = nil
        pickedDecision = id
    }

    /// The same answer for several cards. One 5 seconds, one undo, then one card after the other.
    func answerTogether(_ group: DecisionGroup, only cards: Set<String>) {
        let chosen = group.decisions.filter { d in d.card.map { cards.contains($0.id) && !answered($0.id) && deliveryBusy($0.id) == nil } ?? false }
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
            for item in outbox.undoTogether(id) { giveBack(item, Self.trelloBusyNotice) }
            if !result.sent.isEmpty, !sample { say(result.sent.count == added.count ? String(localized: "Sent to all \(added.count) tasks.", table: "AppMessages", bundle: .cherry) : String(localized: "Sent to \(result.sent.count) of \(added.count) tasks.", table: "AppMessages", bundle: .cherry)) }
        }
    }

    /// Between two cards none is being sent, so the time decides.
    func outboxStarted(_ group: String) -> Bool { outbox.items.contains { $0.group == group && ($0.sending || $0.sendAt <= Date()) } }

    /// Takes back every answer of a group that is not being sent yet.
    func undoTogether(_ group: String) {
        let back = outbox.undoTogether(group)
        for item in back { chatAnswerSettled(card: item.id, event: .undone) }
        guard let first = back.first else { return }
        forward = false
        pickedGroup = decisionGroups.contains { $0.id == first.text } ? first.text : nil
    }

    func dismiss(_ trouble: AnswerTrouble) { troubles.removeAll { $0.id == trouble.id } }
    /// For extension files, which can't set `troubles` themselves.
    func report(_ trouble: AnswerTrouble) { troubles.append(trouble) }

    /// The one place that writes to Trello.
    @discardableResult
    private func post(_ item: PendingAnswer) async -> SendResult {
        if sample { // it has no Trello access, so there is nothing to send with
            sent[item.id] = FollowedAnswer(card: item.id, window: AnswerWindow(askAt: now), title: item.title, at: now)
            outbox.finish(item.id)
            say(String(localized: "Sample board: nothing was sent", table: "AppMessages", bundle: .cherry))
            chatAnswerSettled(card: item.id, event: .notSent(String(localized: "Sample board: nothing was sent", table: "AppMessages", bundle: .cherry)))
            return .notSent("")
        }
        let from = folder
        // The builder hears about a merge conflict whatever the answer is. What goes back into the box is only what was typed.
        var going = item
        going.text = answerWithConflict(item.text, ask: item.ask, check: sendBack15.ledger.questionChecks[item.id])
        let result = await send(going, from: from)
        switch result {
        case .sent(let window):
            if folder == from { follow(going, window) }
            vaultAnswer(card: item.id, title: item.title, text: item.text)
            say(String(localized: "Answer sent. The dispatcher reads it within a minute.", table: "AppMessages", bundle: .cherry))
            chatAnswerSettled(card: item.id, event: .sent)
        case .notSent(let why):
            giveBack(item, why == trelloBusy ? Self.trelloBusyNotice : String(localized: "This answer was not sent. \(why)", table: "AppMessages", bundle: .cherry))
            chatAnswerSettled(card: item.id, event: .notSent(why))
        case .unsure(let why):
            giveBack(item, why)
            chatAnswerSettled(card: item.id, event: .notSent(why)) // not known to be on the card, so never shown as applied
        }
        outbox.finish(item.id)
        if case .sent = result { return result }
        commentsSeen[item.id] = nil // read the question again
        // Read again soon to show where it went, unless Trello asked for a pause.
        switch result { case .notSent(let why), .unsure(let why): if !why.contains(trelloBusy) { hurryTrello() }; default: break }
        return result
    }

    private func follow(_ item: PendingAnswer, _ window: AnswerWindow) {
        var followed = FollowedAnswer(card: item.id, window: window, title: item.title, at: Date())
        followed.followUp = overrideAfter(item.text, typed: item.typed, window: window)
        sent[item.id] = followed
        comments[item.id, default: []].append(TrelloComment(at: Date(), text: item.text))
    }

    /// Sends an answer the app wrote itself, such as a merge conflict for the builder: no 5 seconds, nothing in the user's box.
    func answerWithoutUndo(card: String, title: String, text: String, ask: TrelloComment) async -> SendBackProblem? {
        guard !answered(card) else { return SendBackProblem(message: String(localized: "An answer for this card is already on its way.", table: "AppMessages", bundle: .cherry)) }
        let from = folder, item = PendingAnswer(id: card, title: title, text: text, typed: false, ask: ask, sendAt: Date())
        switch await send(item, from: from) {
        case .sent(let window):
            if folder == from { follow(item, window) }
            return nil
        case .notSent(let why), .unsure(let why):
            commentsSeen[card] = nil // read the question again
            return SendBackProblem(message: why)
        }
    }

    private func send(_ item: PendingAnswer, from folder: String) async -> SendResult {
        do {
            let t = try await trelloAccess()
            guard self.folder == folder else { return .notSent(String(localized: "The dispatcher folder was changed.", table: "AppMessages", bundle: .cherry)) }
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
            if f.pickedAt != nil {
                sent[id] = f; hurryTrello(); say(String(localized: "The dispatcher got your answer.", table: "AppMessages", bundle: .cherry))
                if let text = f.followUp { Task { await sendOverride(id, text, title: s.title) } }
            }
            else if f.finished { sent[id] = nil } // lost or stopped: it can be answered again
            else { sent[id] = f } // warned, still followed
            if let message { troubles.append(AnswerTrouble(title: s.title, message: message, card: id)) }
        }
    }

    /// Carries a typed answer's text to the builder after the dispatcher resumed the card to the checks, which pass it to nobody.
    private func sendOverride(_ card: String, _ text: String, title: String) async {
        guard let data = files.value else { overrideFailed(card, text, title, String(localized: "The dispatcher's files could not be read.", table: "AppMessages", bundle: .cherry)); return }
        if let why = overrideProblem(card: card, dispatcher: data) { overrideFailed(card, text, title, why); return }
        let source = detailSource, store = store
        do {
            let t = try await trelloAccess()
            guard source == detailSource else { return }
            let r = await Web.load(t.writer.comment(card: card, text: text), store: store)
            guard source == detailSource else { return }
            guard r.status == 200 else { overrideFailed(card, text, title, r.status.map { String(localized: "The comment was refused (error \($0)).", table: "AppMessages", bundle: .cherry) } ?? String(localized: "The comment could not be sent.", table: "AppMessages", bundle: .cherry)); return }
            noteSentComment(card, (try? decodeComment(r.data)) ?? TrelloComment(at: Date(), text: text))
            say(String(localized: "Your text went to the builder as an override.", table: "AppMessages", bundle: .cherry))
        } catch { overrideFailed(card, text, title, "\(error).") }
    }

    private func overrideFailed(_ card: String, _ text: String, _ title: String, _ why: String) {
        if onCherry { commentDrafts[card] = text } else { copy(text) }
        let where_ = onCherry ? String(localized: "It is in the card's comment box, ready to send.", table: "AppMessages", bundle: .cherry) : String(localized: "It is on the clipboard.", table: "AppMessages", bundle: .cherry)
        troubles.append(AnswerTrouble(title: title, message: String(localized: "Your text did not reach the builder. \(why) \(where_)", table: "AppMessages", bundle: .cherry), card: card))
    }

    /// Internal for step 10's onboarding cards, which read the board fresh first.
    func hurryTrello() { if !schedule.backingOff { nextTrello = .distantPast } }

    private func saveOutbox() {
        guard !sample else { return }
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        do {
            try JSONEncoder().encode(outbox).write(to: outboxFile, options: .atomic)
            outboxSaveFailed = false
        } catch {
            if !outboxSaveFailed { say(String(localized: "Cherry Flow could not save answers on their way (\(error.localizedDescription)). If it quits now, it can't tell you about them later.", table: "AppMessages", bundle: .cherry)) }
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
            if detailSource == detailSnapshotSource,
               let t = task(key) ?? snapshot.tasks.first(where: { $0.shortLink == key }) {
                if openTask == t.id { loadDetails(t.id) }
                else { openTask = t.id }
            } else { say(String(localized: "That card is not on the board any more", table: "AppMessages", bundle: .cherry)) }
            return
        }
        if !sample { NSWorkspace.shared.open(url) } else { say(String(localized: "Sample board: this would open \(url.host ?? String(localized: "a page", table: "AppMessages", bundle: .cherry))", table: "AppMessages", bundle: .cherry)) }
    }

    // MARK: Cherry Flow only: moving, comments, new tasks

    /// The description follows the board, including saved edits while a comment read is in flight.
    func detailDescription(_ card: String) -> String? {
        guard sample || (readFolder == folder && trelloStore == store) else { return nil }
        return trelloCard(card)?.desc
    }

    func panelComments(_ card: String) -> CardDetails? {
        guard canEditCardRelations else { return nil }
        if sample { return CardDetails(comments: comments[card] ?? []) }
        return details[card]
    }

    private func resetCardDetails() {
        invalidateCardRelationsIndex()
        detailSource = UUID()
        openTask = nil
        details = [:]
        detailRecency = []
        lastPanelCard = nil
        comments = [:]
        commentsSeen = [:]
        unread = []
        shipped13.asked.removeAll()
        shipped13.askedRolloutMerged.removeAll()
        detailReads.reset()
    }

    private func keepDetails(_ card: String, _ value: CardDetails) {
        detailRecency.removeAll { $0 == card }
        detailRecency.append(card)
        if detailRecency.count > 32, let oldest = detailRecency.firstIndex(where: { $0 != openTask }) {
            details[detailRecency.remove(at: oldest)] = nil
        }
        if details[card] != value { details[card] = value }
    }

    private func openCardDetails(_ card: String) {
        let returningFromAnotherCard = lastPanelCard.map { $0 != card } ?? false
        lastPanelCard = card
        loadDetails(card, reopening: returningFromAnotherCard)
        if let desc = detailDescription(card) {
            resolveUnknownCardDependencies(for: card, desc: desc, origin: currentCardRelationsOrigin)
        }
    }

    nonisolated private static func readDetailComments(_ card: String, origin: CardRelationsOrigin) async -> [TrelloComment]? {
        guard let board = origin.boardID else { return nil }
        let reader = TrelloReader(boardID: board, key: "", token: "")
        let response = await Web.load(reader.comments(card: card), store: origin.store)
        guard response.status == 200 else { return nil }
        return try? decodeComments(response.data)
    }

    /// Reads the latest comments even when the panel already has a confirmed list to show.
    @discardableResult
    func loadDetails(_ card: String, reopening: Bool = false, after: CardDetailReads.Completion? = nil) -> Task<Void, Never>? {
        guard canEditCardRelations else { after?(false); return nil }
        if sample { after?(true); return nil }
        let origin = currentCardRelationsOrigin
        let key = CardRelationsDraftKey(origin: origin, cardID: card)
        let source = detailSource
        return detailReads.request(key, reopening: reopening, after: after) {
            guard source == self.detailSource else { return nil }
            return await self.detailCommentLoader(card, origin)
        } publish: { found in
            guard source == self.detailSource, origin == self.currentCardRelationsOrigin else { return false }
            var detail = self.details[card] ?? CardDetails(comments: [], hasReadComments: false)
            if let found {
                detail = CardDetails(comments: found)
                self.comments[card] = found
            } else {
                detail.problem = String(localized: "The comments could not be read", table: "AppMessages", bundle: .cherry)
            }
            self.keepDetails(card, detail)
            return found != nil
        }
    }

    /// Applies an already-saved description to only the saved card in current board state and guards it against older in-flight polls.
    func applySavedCardDescription(_ cardID: String, desc: String, origin: CardRelationsOrigin) {
        guard origin == currentCardRelationsOrigin else { return }
        boardWriteSeq += 1
        let key = CardRelationsDraftKey(origin: origin, cardID: cardID)
        savedCardDescriptions[key] = SavedCardDescription(origin: origin, cardID: cardID, desc: desc, seq: boardWriteSeq)
        trello.value = trello.value.map { applyingCardDescription(desc, to: $0, cardID: cardID) }
        rebuild()
    }

    func setCardBusy(_ cardID: String, _ busy: Bool) {
        if busy { busyCards.insert(cardID) } else { busyCards.remove(cardID) }
    }

    /// Where a card may be moved from where it is now.
    func moves(for task: TaskItem) -> [ListKind] { onCherry ? [ListKind.ready, .backlog, .discarded].filter { canMove(from: task.list, to: $0) } : [] }

    /// Dragging cards onto a column. Returns whether anything was taken.
    @discardableResult func dropped(_ ids: [String], on kind: ListKind) -> Bool {
        guard onCherry else { return false }
        let tasks = ids.compactMap { task($0) }.filter { canMove(from: $0.list, to: kind) }
        for t in tasks { move(t, to: kind) }
        if tasks.isEmpty, !ids.isEmpty { say(String(localized: "Cards go by hand only to Ready, Backlog or Discarded", table: "AppMessages", bundle: .cherry)) }
        return !tasks.isEmpty
    }

    func move(_ task: TaskItem, to kind: ListKind) {
        guard onCherry, canMove(from: task.list, to: kind), !busyCards.contains(task.id) else { return }
        if sample { say(String(localized: "Sample board: \(task.title) would move to \(kind.displayName)", table: "AppMessages", bundle: .cherry)); return }
        guard let list = lists[kind] else { say(String(localized: "\(kind.displayName) is not on the board", table: "AppMessages", bundle: .cherry)); return }
        busyCards.insert(task.id)
        Task {
            defer { busyCards.remove(task.id) }
            let r = await Web.load(CherryWriter().move(card: task.id, toList: list))
            say(r.status == 200 ? String(localized: "Moved to \(kind.displayName)", table: "AppMessages", bundle: .cherry) : String(localized: "Not moved. \(agentError(r))", table: "AppMessages", bundle: .cherry))
            hurryTrello()
        }
    }

    /// A comment as the user, on any card. The dispatcher reads `override:` and answers from it as it did on Trello.
    func comment(on card: String) {
        let text = (commentDrafts[card] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard onCherry, !text.isEmpty, !busyCards.contains(card) else { return }
        if let busy = deliveryBusy(card) { say(busy); return }
        if text.utf16.count > 16_384 { say(String(localized: "A comment takes at most \(16_384.formatted()) characters", table: "AppMessages", bundle: .cherry)); return }
        if sample { commentDrafts[card] = nil; say(String(localized: "Sample board: nothing was sent", table: "AppMessages", bundle: .cherry)); return }
        busyCards.insert(card)
        let typed = commentDrafts[card] ?? ""
        let source = detailSource, store = store
        Task {
            defer { busyCards.remove(card) }
            guard source == detailSource else { return }
            let r = await Web.load(CherryWriter().comment(card: card, text: text), store: store)
            guard source == detailSource else { return }
            if r.status == 200 {
                commentDrafts[card] = draftAfterSend(current: commentDrafts[card], sent: typed) // CF-287: a note added meanwhile stays
                noteSentComment(card, (try? decodeComment(r.data)) ?? TrelloComment(at: Date(), text: text))
                say(String(localized: "Comment added", table: "AppMessages", bundle: .cherry))
            } else { say(String(localized: "Not sent. \(agentError(r))", table: "AppMessages", bundle: .cherry)) }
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
                guard let helper, helper.repos[repo] != nil else { throw Problem(description: String(localized: "The dispatcher has no T3 project for \(repo)", table: "AppMessages", bundle: .cherry)) }
                guard let node = Node.find(dispatcher: folder) else { throw Problem(description: String(localized: "The node command was not found", table: "AppMessages", bundle: .cherry)) }
                let said = try await withAppPick(.newTask, repo: repo, project: project) { pick in try await node.run(prompt: taskDraftPrompt(project: project, repo: repo, request: request, cards: Array(open), projectRules: projectRulesText(project))) {
                    taskStart(helper, repo: repo, promptFile: $0, pick: pick) ?? []
                } }
                guard let thread = startedThread(said) else { throw Problem(description: String(localized: "T3 did not name the new thread", table: "AppMessages", bundle: .cherry)) }
                taskDraft.thread = thread
                await followDraft(thread)
            } catch { taskDraft = TaskDraftState(problem: String(localized: "The helper could not start: \(String(describing: error))", table: "AppMessages", bundle: .cherry)) }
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
            else { taskDraft = TaskDraftState(problem: String(localized: "The helper answered without a card. Its answer:\n\(String(answer.prefix(1500)))", table: "AppMessages", bundle: .cherry), thread: thread) }
            if let helper, let node = Node.find(dispatcher: folder) { _ = try? await node.run([helper.t3ctl, "settle", "--thread", thread]) }
            return
        }
        if taskDraft.thread == thread { taskDraft = TaskDraftState(problem: String(localized: "No draft after 15 minutes. Look at the thread \"Cherry Flow new task\" in T3.", table: "AppMessages", bundle: .cherry)) }
    }

    func forgetDraft() { taskDraft = TaskDraftState() }

    /// Creates the task as the user. Returns false when it was not created, after saying why.
    func createTask(title: String, desc: String, in kind: ListKind) async -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard onCherry, [.toDo, .backlog].contains(kind), !title.isEmpty else { return false }
        if desc.utf16.count > 16_384 { say(String(localized: "A description takes at most \(16_384.formatted()) characters", table: "AppMessages", bundle: .cherry)); return false }
        if sample { say(String(localized: "Sample board: nothing was created", table: "AppMessages", bundle: .cherry)); return true }
        guard let list = lists[kind] else { say(String(localized: "\(kind.displayName) is not on the board", table: "AppMessages", bundle: .cherry)); return false }
        let r = await Web.load(CherryWriter().create(list: list, name: title, desc: desc))
        guard r.status == 200 else { say(String(localized: "Not created. \(agentError(r))", table: "AppMessages", bundle: .cherry)); return false }
        let id = (try? JSONSerialization.jsonObject(with: r.data) as? [String: Any])?["id"] as? String ?? ""
        say(String(localized: "Created \(id) in \(kind.displayName)", table: "AppMessages", bundle: .cherry))
        taskDraft = TaskDraftState()
        hurryTrello()
        return true
    }

    /// The whole notice for answers Trello held back. `trelloBusy` itself stays English: CherryCore matches on it.
    static let trelloBusyNotice = String(localized: "This answer was not sent. Trello is asking for fewer requests. Try again in a few minutes.", table: "AppMessages", bundle: .cherry)

    func agentError(_ r: (status: Int?, data: Data)) -> String {
        if let message = (try? JSONSerialization.jsonObject(with: r.data) as? [String: Any])?["error"] as? String { return message }
        return r.status.map { String(localized: "CherryAgent answered with error \($0).", table: "AppMessages", bundle: .cherry) } ?? String(localized: "CherryAgent did not answer. Is it running?", table: "AppMessages", bundle: .cherry)
    }

    func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled { notice = nil } }
    }

    // MARK: Renaming and deleting projects and features (step 5)

    /// What the rename or delete sheet shows. Only on Cherry Flow, where CherryAgent can change the cards.
    enum GroupEdit: Identifiable, Equatable {
        case renameProject(String), deleteProject(String)
        case renameFeature(project: String, feature: String), deleteFeature(project: String, feature: String)
        var id: String {
            switch self {
            case .renameProject(let p): "rp\n\(p)"
            case .deleteProject(let p): "dp\n\(p)"
            case .renameFeature(let p, let f): "rf\n\(p)\n\(f)"
            case .deleteFeature(let p, let f): "df\n\(p)\n\(f)"
            }
        }
        var project: String { switch self { case .renameProject(let p), .deleteProject(let p), .renameFeature(let p, _), .deleteFeature(let p, _): p } }
        var feature: String? { switch self { case .renameFeature(_, let f), .deleteFeature(_, let f): f; default: nil } }
    }
    var groupEdit: GroupEdit?
    private(set) var groupBusy = false
    /// Cards this session discarded, so a board read from before the discard doesn't bring a deleted project back.
    @ObservationIgnored private var justDiscarded: Set<String> = []

    /// Other holds cards with no project: it has no name to change and no cards of its own to delete.
    func canEditGroup(project: String) -> Bool { onCherry && !sameName(project, "Other") }
    func canEditGroup(feature: String) -> Bool { onCherry && !feature.isEmpty }

    /// The sidebar's projects: a deleted one stays out while it has only Done and Discarded cards.
    var sidebarProjects: [String] { projectsWithAdded.filter { p in !book.hiddenProjects.contains { sameName($0, p) } } }

    /// What the sheet tells him before he confirms.
    struct GroupCounts: Equatable { var all = 0, open = 0, running = 0, deliverables = 0 }
    func groupCounts(_ e: GroupEdit) -> GroupCounts {
        let mine = boardCards.filter { c in sameName(c.project, e.project) && (e.feature.map { f in c.feature.map { sameName($0, f) } == true } ?? true) }
        let open = Set(cardsToDiscard(mine, project: e.project, feature: e.feature).map(\.id))
        let running = snapshot.tasks.filter { open.contains($0.id) && ($0.running || [.building, .verifying].contains($0.list)) }.count
        let deliverables = book.deliverables.filter { d in sameName(d.project, e.project) && (e.feature.map { sameName(d.feature, $0) } ?? true) && d.acceptedAt == nil }.count
        return GroupCounts(all: mine.count, open: open.count, running: running, deliverables: deliverables)
    }

    /// Why this name can't be used, or nil. Checked again by CherryAgent.
    func renameProblem(_ e: GroupEdit, to name: String) -> String? {
        if let f = e.feature { return groupNameProblem(name, .feature) ?? book.renameProblem(feature: f, in: e.project, to: name) }
        // The dispatcher's businesses are CherryAgent's to check: it knows them and the names they are shown under.
        return projectRenameProblem(from: e.project, to: name, businesses: []) ?? book.renameProblem(project: e.project, to: name)
    }

    /// Renames every card of the project, Done too, then the deliverables, colors and drafts that name it. Nil when done, else why not.
    func renameProject(_ from: String, to raw: String) async -> String? {
        let to = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canEditGroup(project: from) else { return String(localized: "Projects can be renamed on Cherry Flow only.", table: "AppMessages", bundle: .cherry) }
        guard !groupBusy else { return String(localized: "Something is being changed already.", table: "AppMessages", bundle: .cherry) }
        if let why = renameProblem(.renameProject(from), to: to) { return why }
        guard sample || bookBoard != nil else { return String(localized: "The board has not been read yet.", table: "AppMessages", bundle: .cherry) }
        groupBusy = true
        defer { groupBusy = false }
        if !sample {
            let r = await Web.load(CherryWriter().renameProject(from: from, to: to))
            guard r.status == 200 else { return String(localized: "Not renamed. \(agentError(r))", table: "AppMessages", bundle: .cherry) }
        }
        trello.value = trello.value.map { editingCards($0) { c in if let n = renamedTitle(c.name, from: from, to: to) { c.name = n } } }
        edit { $0.renameProject(from, to: to) }
        moveProjectSettings(from: from, to: to)
        colors.rename(project: from, to: to)
        if !sample { saveColors() }
        for d in featureDrafts.active + featureDrafts.archived where sameName(d.project, from) { changeFeature(d.id) { $0.project = to } }
        renameAddRepoProject(from: from, to: to)
        if let p = project, sameName(p, from) { project = to }
        rebuild()
        followDeliverables()
        say(sample ? String(localized: "Sample board: \(from) would be called \(to)", table: "AppMessages", bundle: .cherry) : String(localized: "\(from) is now \(to)", table: "AppMessages", bundle: .cherry))
        // CF-413: after the message above, so a failed move stays on screen. A spelling the sidebar shows differently is matched
        // when the card or the sheet opens (`reconcileRulesKey`).
        moveRules(from: from, to: to)
        hurryTrello()
        return nil
    }

    /// Rewrites the `Topic:` line of every card of the feature, Done too; a feature set by hand or from a label is renamed in the book.
    func renameFeature(_ from: String, in project: String, to raw: String) async -> String? {
        let to = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canEditGroup(feature: from) else { return String(localized: "Features can be renamed on Cherry Flow only.", table: "AppMessages", bundle: .cherry) }
        guard !groupBusy else { return String(localized: "Something is being changed already.", table: "AppMessages", bundle: .cherry) }
        if let why = renameProblem(.renameFeature(project: project, feature: from), to: to) { return why }
        guard let board = trustedBoard else { return String(localized: "The board has not been read yet.", table: "AppMessages", bundle: .cherry) }
        let cards = board.of(project: project, feature: from)
        let descs = Dictionary(cards.map { ($0.id, trelloCard($0.id)?.desc ?? "") }, uniquingKeysWith: { a, _ in a })
        let split = featureRenameSplit(cards, descs: descs, handSet: book.features, from: from)
        groupBusy = true
        defer { groupBusy = false }
        if !sample, !split.store.isEmpty {
            let r = await Web.load(CherryWriter().renameTopic(cards: split.store, from: from, to: to))
            guard r.status == 200 else { return String(localized: "Not renamed. \(agentError(r))", table: "AppMessages", bundle: .cherry) }
        }
        let rewritten = Set(split.store)
        trello.value = trello.value.map { editingCards($0) { c in if rewritten.contains(c.id), let d = renamedTopic(c.desc, from: from, to: to) { c.desc = d } } }
        edit { $0.renameFeature(from, in: project, to: to, cards: split.book) }
        colors.rename(topic: from, to: to, project: project)
        if !sample { saveColors() }
        if topic == from { topic = to }
        rebuild()
        followDeliverables()
        say(sample ? String(localized: "Sample board: \(from) would be called \(to)", table: "AppMessages", bundle: .cherry) : String(localized: "\(from) is now \(to)", table: "AppMessages", bundle: .cherry))
        hurryTrello()
        return nil
    }

    /// Discards every open card of the project, running ones too; Done cards and accepted deliverables stay.
    func deleteProject(_ project: String) async -> String? {
        guard canEditGroup(project: project) else { return String(localized: "Projects can be deleted on Cherry Flow only.", table: "AppMessages", bundle: .cherry) }
        return await discardGroup(.deleteProject(project)) {
            $0.dropProject(project)
            if let p = self.project, sameName(p, project) { self.project = nil; self.topic = nil }
            self.dropRules(project) // CF-413: a deleted project's rules leave project-rules.json
            self.closeAddRepoIfMatching(project: project)
        }
    }

    func deleteFeature(_ feature: String, in project: String) async -> String? {
        guard canEditGroup(feature: feature) else { return String(localized: "Features can be deleted on Cherry Flow only.", table: "AppMessages", bundle: .cherry) }
        return await discardGroup(.deleteFeature(project: project, feature: feature)) {
            $0.dropFeature(feature, in: project)
            if self.topic == feature { self.topic = nil }
        }
    }

    private func discardGroup(_ e: GroupEdit, book change: (inout DeliverableBook) -> Void) async -> String? {
        guard !groupBusy else { return String(localized: "Something is being changed already.", table: "AppMessages", bundle: .cherry) }
        guard let board = trustedBoard else { return String(localized: "The board has not been read yet.", table: "AppMessages", bundle: .cherry) }
        let ids = cardsToDiscard(board, project: e.project, feature: e.feature).map(\.id)
        groupBusy = true
        defer { groupBusy = false }
        if !sample, !ids.isEmpty {
            let r = await Web.load(CherryWriter().discard(cards: ids))
            guard r.status == 200 else { return String(localized: "Not deleted. \(agentError(r))", table: "AppMessages", bundle: .cherry) }
            justDiscarded.formUnion(ids)
        }
        trello.value = trello.value.map { discarding($0, cards: Set(ids)) }
        edit(change)
        rebuild()
        followDeliverables()
        let what = e.feature ?? e.project
        say(sample ? String(localized: "Sample board: \(what) would be deleted, \(ids.count) cards discarded", table: "AppMessages", bundle: .cherry) : ids.isEmpty ? String(localized: "\(what) deleted", table: "AppMessages", bundle: .cherry) : String(localized: "\(what) deleted: \(ids.count) cards moved to Discarded", table: "AppMessages", bundle: .cherry))
        hurryTrello()
        return nil
    }

    /// A deleted project with open cards again (one created later, or moved back from Discarded) shows again.
    private func unhideProjects(_ cards: [FeatureCard]) {
        justDiscarded.subtract(cards.filter { $0.seen.stage == .dropped }.map(\.id))
        guard !book.hiddenProjects.isEmpty else { return }
        let open = Set(cards.filter { ![.done, .dropped].contains($0.seen.stage) && !justDiscarded.contains($0.id) }.map(\.project))
        edit { $0.unhide(openProjects: open) }
    }

    // MARK: New feature

    /// The full-window flow is on screen.
    var featureOpen = false
    /// The draft on screen. Nil shows the start.
    var featureShown: String?
    /// The draft waiting for confirmation to be deleted.
    var draftToDelete: String?
    private(set) var featureDrafts = FeatureDrafts()
    /// What a helper is doing for a draft right now, in words. Nothing else starts on that draft meanwhile.
    private(set) var featureWork: [String: String] = [:]
    /// The one step that can't be cancelled; `featureWork` holds it as shown, so it is compared in the same language.
    static let creatingCards = String(localized: "Creating the cards", table: "AppMessages", bundle: .cherry)
    private(set) var featureProblems: [String: String] = [:]
    /// The interviewer found nothing material open. Shown on the lock card until he locks or adds one more thing.
    private(set) var lockProposals: [String: DeliverableDraft] = [:]
    /// The card a refusal named, so the review opens on it.
    var featureFocus: [String: String] = [:]
    /// The planning step each draft's helper is on, or was on last, when it began, and which round of the check it is (the checklist).
    private(set) var featureStep: [String: PlanStep] = [:]
    private(set) var featureStepSince: [String: Date] = [:]
    private(set) var featureRound: [String: Int] = [:]
    @ObservationIgnored private var featureTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var featureBoard: String?
    @ObservationIgnored private var featureSaveFailed = false
    @ObservationIgnored private var calibration = Calibration()
    @ObservationIgnored private var sampleReopened: [String: DeliverableField] = [:]
    private enum FeatureTask { @TaskLocal static var id: UUID? }
    @ObservationIgnored private var activeFeatureTaskIDs: [String: Set<UUID>] = [:]
    @ObservationIgnored private var deletionCancelledTasks: Set<UUID> = []
    /// Files a helper said it could not open, by draft: ids of the files, for the amber line with Try again.
    private(set) var featureUnread: [String: [String]] = [:]
    /// Why a file was not attached, by draft id (the start screen's id too). Cleared by the next attach.
    private(set) var featureFileProblems: [String: String] = [:]

    /// The start screen's project, text and files. Closing the flow keeps them, copies included; starting the interview clears them.
    var featureStartForm = FeatureStartForm()
    /// The flow was opened from Overview's big button, so it grows from there rather than from the toolbar.
    var featureFromHero = false

    /// New features are created through CherryAgent, so only on Cherry Flow.
    var canPlanFeatures: Bool { onCherry }
    func featureDraft(_ id: String?) -> FeatureDraft? { id.flatMap { featureDrafts.draft($0) } }
    var shownFeature: FeatureDraft? { featureDraft(featureShown) }
    /// How often he takes the recommendation (decision 27).
    var recommendationShare: Double? { recommendationRate(featureDrafts.active + featureDrafts.archived) }

    /// The project's rules block for an agent prompt (interview, planner, card draft, chat), read from
    /// `project-rules.json` each time so the prompt gets the rules as they are now. Nil without free text.
    func projectRulesText(_ project: String) -> String? {
        let book = ProjectRulesBook.load(url: projectRulesURL(home: FileManager.default.homeDirectoryForCurrentUser))
        return projectRulesBlock(project: project, rules: book[project])
    }

    /// The repos a project's cards use, or every repo the dispatcher serves when none does yet.
    func featureRepos(_ project: String) -> [String] {
        // CF-422: exactly what Settings › Projects › Repos lists: the plan check's rule (its fallback included), with config.json's
        // owner first and no repo another project owns.
        projectRepos(project).map(\.repo)
    }

    /// `featureRepos` with the other projects' repos and the project's business, for the repo problem's how (CF-421).
    /// The repos counted are Settings' list (CF-422); the owners and the business come from the chat's rule.
    func featureProjectRepos(_ project: String) -> ProjectRepos {
        let served = sample ? Set(snapshot.tasks.compactMap(\.repo)) : repos ?? []
        let added = Dictionary(step9ByProject.keys.map { ($0, addedRepoNames($0)) }, uniquingKeysWith: { $0.union($1) })
        // The business a renamed project kept (CF-421 F7), as `projectBusiness()` reads it, when config.json still has it.
        let kept = sample ? [:] : step9ByProject.compactMapValues(\.business).filter { configBusinesses.contains($0.value.lowercased()) }
        var out = CherryCore.featureProjectRepos(project: project, tasks: snapshot.tasks, served: served, added: added,
                                                 businesses: sample ? [:] : repoBusinesses, configBusinesses: sample ? [] : configBusinesses, kept: kept)
        out.repos = Set(featureRepos(project))
        out.owners = out.owners.filter { !out.repos.contains($0.key) }
        out.registered.subtract(out.repos)
        return out
    }

    /// "Register the repo…" (CF-421): Add project… with the project's name filled in. A draft already there resumes instead.
    func registerRepo(for project: String) {
        loadProjectDraft()
        if projectDraft == nil { projectStartForm = (project, []) }
        openAddProject(self)
    }

    func openFeatureFlow(_ id: String? = nil, fromHero: Bool = false) {
        guard canPlanFeatures else { return }
        featureFromHero = fromHero
        if let id, featureDrafts.draft(id)?.archivedAt != nil { editFeatureDrafts { _ = $0.restore(id: id, now: Date()) } }
        featureShown = id
        if let id { notifier?.remove(["plan-\(id)"]) }
        openTask = nil // its Esc would compete with the flow's
        addingProject = false // step 10: one full-window flow at a time; the Add project… draft is kept
        featureOpen = true
        showWindow()
    }

    /// `--fly-probe`: the sample board gets a planned feature of `cards` cards, and the flow opens on its review (CF-335).
    private func openFlyProbe(_ cards: Int) {
        let project = snapshot.tasks.first(where: { $0.repo != nil })?.project ?? "Storefront"
        let repo = featureRepos(project).first ?? "acme/storefront"
        var d = SampleFeature.manyCards(cards, project: project, repo: repo, at: now)
        // `--fly-probe-refuse`: a plan the check blocks, so Create fails and the probe must say so and stop.
        if CommandLine.arguments.contains("--fly-probe-refuse") { d.plan?.cards[0].repo = "nowhere/none" }
        // CF-419: one objection, so Create asks first; and the card to open in the inspector before Create.
        if FlyProbe.objections { d.plan?.objections = [FlyProbe.objection] }
        if let ref = FlyProbe.editor { featureFocus[d.id] = ref }
        editFeatureDrafts { $0.save(d) }
        openFeatureFlow(d.id)
    }

    /// Esc. The draft stays as it is, with its threads; a created feature whose deliverable is saved is put away.
    func closeFeatureFlow() {
        featureOpen = false
        if let id = featureShown, featureDraft(id)?.phase == .created { saveCreatedFeature(id) }
    }

    /// No helper is working on it and it waits on one: shown with "Try again", for a failed helper or after a restart.
    func featureStalled(_ d: FeatureDraft) -> Bool {
        guard featureWork[d.id] == nil else { return false }
        switch d.phase {
        case .deliverable: return !d.locked && d.open == nil && lockProposals[d.id] == nil
        case .research, .cards, .check: return true
        case .review: return d.estimate == nil && !pastHistory(d.project).isEmpty
        case .created: return featureProblems[d.id] != nil
        }
    }

    /// Throws a draft away for good, after he confirmed it.
    /// Research → cards → check → estimate, for the waiting screen.
    func planChecklist(_ d: FeatureDraft) -> [PlanStepRow] {
        let working = featureWork[d.id] != nil && featureWork[d.id] != Self.creatingCards // the estimate runs once the check passed, in review
        let current = featureStep[d.id] ?? (d.verification == nil ? nil : .check)
        return CherryCore.planChecklist(phase: d.phase, current: current, working: working, failed: featureProblems[d.id] != nil,
                                        round: featureRound[d.id] ?? d.verification?.round ?? 0)
    }

    /// The estimate is being made: the check passed, so the draft is in review already, but the checklist stays until it is done.
    func featureEstimating(_ id: String) -> Bool { featureWork[id] != nil && featureStep[id] == .estimate }

    /// Stops waiting for the helper. The draft stays as it was before the step; Try again starts the step again.
    /// The helper's thread in T3 is not stopped. Creating the cards can't be cancelled: it is one call that either happens or not.
    func cancelFeatureWork(_ id: String) {
        guard let task = featureTasks[id], featureWork[id] != Self.creatingCards else { return }
        task.cancel()
        featureTasks[id] = nil
        featureWork[id] = nil
    }
    func canCancelFeatureWork(_ id: String) -> Bool { featureWork[id] != nil && featureWork[id] != Self.creatingCards }

    private func step(_ id: String, _ s: PlanStep, round: Int? = nil) {
        featureStep[id] = s
        featureStepSince[id] = Date()
        if let round { featureRound[id] = round }
    }

    func askToDeleteDraft(_ id: String) {
        switch draftDeletionCheck(draftDeletionContext(id)) {
        case .allowed: draftToDelete = id
        case .refused(let why): say(refusalText(why))
        }
    }

    func canDeleteDraft(_ id: String) -> Bool {
        if case .allowed = draftDeletionCheck(draftDeletionContext(id)) { return true }
        return false
    }

    func draftDeletionCount(_ id: String) -> Int {
        if case .allowed(let cards, _) = draftDeletionCheck(draftDeletionContext(id)) { return cards.count }
        return 0
    }

    private func draftDeletionContext(_ id: String) -> DraftDeletionContext {
        let hasHelper = (featureDrafts.draft(id)?.threads.isEmpty == false) || (activeFeatureTaskIDs[id]?.isEmpty == false)
        let working = featureWork[id] ?? (hasHelper ? "" : nil)
        return DraftDeletionContext(
            drafts: featureDrafts,
            id: id,
            working: working,
            creatingCards: Self.creatingCards,
            busy: groupBusy,
            board: trustedBoard,
            shown: featureShown == id,
            sample: sample
        )
    }

    private struct BoardOrigin: Equatable {
        let folder: String
        let store: CardStore
        let trelloStore: CardStore?
        let trello: String?
        let book: String?
        let feature: String?
    }

    private var currentBoardOrigin: BoardOrigin {
        BoardOrigin(folder: folder, store: store, trelloStore: trelloStore, trello: trelloBoard, book: bookBoard, feature: featureBoard)
    }

    private func isOnBoard(_ origin: BoardOrigin) -> Bool {
        currentBoardOrigin == origin
    }

    private func cancelledForDeletion(_ id: String) -> Bool {
        FeatureTask.id.map(deletionCancelledTasks.contains) == true
    }

    /// Finds the deliverable linked to `draft` by persisted `deliverableID`, or recovers it via rollout/stage card authorship.
    private func deliverableForDraft(_ draft: FeatureDraft) -> Deliverable? {
        if let savedID = draft.deliverableID {
            return book.deliverables.first { $0.id == savedID }
        }
        guard draft.phase == .created else { return nil }
        let createdIDs = Set(draft.created.values)
        guard !createdIDs.isEmpty else { return nil }
        return book.deliverables.first { del in
            del.rollout.map(createdIDs.contains) == true
                || del.stages.contains(where: { $0.card.map(createdIDs.contains) == true })
        }
    }

    /// Deletes a draft for good through CherryCore's ordered steps, discarding any open cards it created.
    func deleteFeatureDraft(_ id: String) async -> String? {
        let ctx = draftDeletionContext(id)
        let title = ctx.drafts.draft(id).map(featureTitle) ?? ""
        let count: Int
        if case .allowed(let cards, _) = draftDeletionCheck(ctx) { count = cards.count } else { count = 0 }
        let wasBusy = ctx.busy
        groupBusy = true
        defer { groupBusy = wasBusy }
        let effects = LiveDraftDeletionEffects(
            model: self,
            id: id,
            draft: ctx.drafts.draft(id),
            origin: currentBoardOrigin
        )
        if let problem = await runDraftDeletion(ctx, effects: effects) { return problem }
        say(draftDeletedText(title: title, cards: count, sample: ctx.sample))
        return nil
    }

    private struct LiveDraftDeletionEffects: DraftDeletionEffects {
        let model: AppModel
        let id: String
        let draft: FeatureDraft?
        let origin: BoardOrigin

        var currentDrafts: FeatureDrafts { model.featureDrafts }

        func cancelHelper() {
            if let runs = model.activeFeatureTaskIDs.removeValue(forKey: id) {
                model.deletionCancelledTasks.formUnion(runs)
            }
            model.featureTasks[id]?.cancel()
            model.featureTasks[id] = nil
            model.featureWork[id] = nil
            if let threads = model.featureDraft(id)?.threads.values {
                for t in threads { model.settleHelper(t) }
            }
        }

        func discard(_ cards: [String]) async -> String? {
            let r = await Web.load(CherryWriter().discard(cards: cards), store: origin.store)
            guard r.status == 200 else {
                return String(localized: "Not deleted. \(model.agentError(r))", table: "AppMessages", bundle: .cherry)
            }
            guard model.isOnBoard(origin) else {
                return refusalText(.boardUnread)
            }
            return nil
        }

        func markDiscarded(_ cards: [String]) {
            guard model.isOnBoard(origin) else { return }
            model.justDiscarded.formUnion(cards)
            model.trello.value = model.trello.value.map { discarding($0, cards: Set(cards)) }
            model.rebuild()
            model.hurryTrello()
        }

        func save(_ drafts: FeatureDrafts) throws {
            try model.persistDraftDeletion(drafts, id: id, fallback: draft, origin: origin)
        }

        func deleteFiles() throws {
            try model.removeFeatureFiles(id)
        }

        func clearState() {
            guard model.isOnBoard(origin) else { return }
            model.featureTasks[id] = nil
            model.featureWork[id] = nil
            model.featureStep[id] = nil
            model.featureStepSince[id] = nil
            model.featureRound[id] = nil
            model.lockProposals[id] = nil
            model.askedAt[id] = nil
            model.featureProblems[id] = nil
            model.featureFocus[id] = nil
            model.featureUnread[id] = nil
            model.featureFileProblems[id] = nil
            model.sampleReopened[id] = nil
            if model.draftToDelete == id { model.draftToDelete = nil }
            if draft?.phase == .created { model.followDeliverables() }
        }

        func closeFlow() {
            guard model.isOnBoard(origin), model.featureShown == id else { return }
            model.featureShown = nil
            model.closeFeatureFlow()
        }
    }

    // Saving drafts. Each board has its own file; one that can't be read is kept aside by `loadFeatureDrafts`.

    private func featureFile(_ board: String) -> URL { featureDraftsFile(folder: AppModel.support, board: board) }

    private func openFeatureDrafts(_ board: String) {
        featureDrafts = FeatureDrafts(); featureBoard = nil; featureShown = nil; featureOpen = false; lockProposals = [:]
        guard !sample else { return }
        do {
            let found = try loadFeatureDrafts(from: featureFile(board), now: Date())
            featureDrafts = found.drafts
            if let aside = found.keptAside { troubles.append(AnswerTrouble(title: String(localized: "New feature", table: "AppMessages", bundle: .cherry), message: String(localized: "The saved feature drafts could not be understood. The file was kept as \(aside.lastPathComponent).", table: "AppMessages", bundle: .cherry), card: "")) }
        } catch {
            troubles.append(AnswerTrouble(title: String(localized: "New feature", table: "AppMessages", bundle: .cherry), message: String(localized: "The saved feature drafts could not be opened, so changes to them are not kept: \(error.localizedDescription)", table: "AppMessages", bundle: .cherry), card: ""))
            return
        }
        featureBoard = board
        editFeatureDrafts { _ = $0.archiveStale(now: Date()) } // archived, never deleted
        importFeatureIdeas() // CF-211: ideas sent from the iPad since the last load
    }

    /// Replaces the drafts and saves them, throwing when they can't be kept, so feature ideas are marked imported only once
    /// their drafts are on disk (CF-211).
    func commitFeatureDrafts(_ next: FeatureDrafts) throws {
        guard !sample, let board = featureBoard else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try saveFeatureDrafts(next, to: featureFile(board))
        featureDrafts = next
    }

    /// Persists the draft removal and, when the draft saved a deliverable in `book`, removes that deliverable too.
    /// Writes to disk before mutating memory and propagates errors so deletion stops before touching files or announcing success.
    private func persistDraftDeletion(_ updated: FeatureDrafts, id: String, fallback draft: FeatureDraft?, origin: BoardOrigin) throws {
        guard isOnBoard(origin) else { throw CocoaError(.fileWriteUnknown) }
        let removedDraft = featureDraft(id) ?? draft
        let target = removedDraft.flatMap(deliverableForDraft)
        var nextBook = book
        if let target { nextBook.remove(target.id) }
        if !sample {
            guard let fBoard = origin.feature else { throw CocoaError(.fileWriteUnknown) }
            if target != nil { guard origin.book != nil else { throw CocoaError(.fileWriteUnknown) } }
            let previousDrafts = featureDrafts
            try FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
            try saveFeatureDrafts(updated, to: featureFile(fBoard))
            if target != nil, let bBoard = origin.book {
                do {
                    try JSONEncoder().encode(nextBook).write(to: bookFile(bBoard), options: .atomic)
                } catch {
                    try? saveFeatureDrafts(previousDrafts, to: featureFile(fBoard))
                    throw error
                }
                bookSaveFailed = false
            }
            featureSaveFailed = false
        }
        featureDrafts = updated
        endFeatureClones(.draftDiscarded(id), draft: removedDraft)
        if let target {
            book = nextBook
            notifier?.remove(["deliverable-\(target.id)"])
            if pickedDeliverable == target.id { pickedDeliverable = nil }
            if topic == target.feature { topic = nil }
        }
    }

    /// Every change to drafts goes through here and is saved at once (decision 19).
    private func editFeatureDrafts(_ change: (inout FeatureDrafts) -> Void) {
        var next = featureDrafts
        change(&next)
        guard next != featureDrafts else { return }
        featureDrafts = next
        guard !sample, let board = featureBoard else { return }
        do {
            try FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
            try saveFeatureDrafts(next, to: featureFile(board))
            featureSaveFailed = false
        } catch {
            if !featureSaveFailed { troubles.append(AnswerTrouble(title: String(localized: "New feature", table: "AppMessages", bundle: .cherry), message: String(localized: "Your feature draft could not be saved: \(error.localizedDescription)", table: "AppMessages", bundle: .cherry), card: "")) }
            featureSaveFailed = true
        }
    }

    /// The single PR toggle on the deliverable panel (CF-276): no reason asked, refused once locked. It keeps the turn, so an
    /// answer the interviewer is writing still lands.
    func setFeatureSinglePR(_ id: String, _ on: Bool) {
        changeKeepingTurn(id) { $0.setSinglePR(on, now: Date()) }
    }

    private func changeFeature(_ id: String, _ edit: (inout FeatureDraft) -> Void) {
        guard var d = featureDrafts.draft(id) else { return }
        edit(&d)
        editFeatureDrafts { $0.save(d) }
    }

    // The interview

    /// Files and links dropped or picked on the start screen: files are copied into the form's own folder as they come, so a file
    /// that moves later is still there; links go into the text, where the interviewer reads them.
    func addToStartForm(_ urls: [URL]) {
        for url in urls {
            if url.isFileURL {
                if let f = prepareFeatureFile(url, draft: featureStartForm.id, have: featureStartForm.files) { featureStartForm.files.append(f) }
            } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                featureStartForm.text = addingLink(url.absoluteString, to: featureStartForm.text)
            }
        }
    }

    /// The ✕ on a file chip of the start screen: the copy is deleted.
    func removeStartFile(_ id: String) {
        guard let f = featureStartForm.files.first(where: { $0.id == id }) else { return }
        featureStartForm.files.removeAll { $0.id == id }
        discardCopy(f)
    }

    /// Start the interview with what the form holds. The form is cleared, keeping the project for next time.
    func startFeatureFromForm() {
        let form = featureStartForm
        guard form.ready else { return }
        startFeature(id: form.id, project: form.project, description: form.text, attachments: form.links, files: form.files, questionLimit: form.limit.value)
        featureStartForm = FeatureStartForm(project: form.project)
    }

    /// Picks the project and describes the feature. The interviewer answers with a name and a size, then the first question.
    /// `id` is the one the start screen made, so the files it copied are already in this draft's folder.
    func startFeature(id: String = UUID().uuidString, project: String, description: String, attachments: [String], files: [FeatureFile] = [], questionLimit: Int? = nil) {
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canPlanFeatures, !text.isEmpty, !project.isEmpty else { return }
        // The app's language now, kept with the draft: its helpers write in it even if he switches the language midway.
        var d = FeatureDraft(id: id, project: project, description: text, attachments: attachments, at: Date(), language: .app)
        d.files = files
        d.questionLimit = questionLimit // saved with the draft, so a restart keeps it (CF-479)
        d.deliverable.stages = defaultStageChoices(projectBook.projects[project])
        applySinglePRDefault(&d)
        editFeatureDrafts { $0.save(d) }
        featureShown = d.id
        interview(d.id, prompt: self.featureInterviewerPrompt(d, description: text),
                  expecting: FeatureReplyKind.interview.subtracting(turnKinds), files: d.files)
    }

    /// What the interviewer may send after the first reply: a question or a lock proposal.
    private let turnKinds = FeatureReplyKind.interview.subtracting(["started"])

    /// His answer to the question on screen: the labels he picked, or his own words.
    func answerFeature(_ id: String, chosen: [String], typed: String?) {
        guard let d = featureDraft(id), !d.locked, let q = d.open, featureWork[id] == nil else { return }
        let typed = typed?.trimmingCharacters(in: .whitespacesAndNewlines)
        let own = typed?.isEmpty == false ? typed : nil
        guard !chosen.isEmpty || own != nil else { return }
        let a = FeatureAnswer(question: q.id, chosen: chosen, typed: own, tookRecommendation: own == nil && chosen == [q.recommended.label], at: Date())
        var taken = false
        changeFeature(id) { taken = $0.answer(a, now: Date()) }
        guard taken, let next = featureDraft(id) else { // refused: the question stays on screen
            featureProblems[id] = String(localized: "That answer could not be taken. The question may have been answered already; reopen its line in the panel to change it.", table: "AppMessages", bundle: .cherry)
            return
        }
        lockProposals[id] = nil
        featureProblems[id] = nil
        let new = next.unsent(for: .interviewer)
        interview(id, prompt: interviewerTurn(answer: a, newFiles: new, draft: next, budget: self.appSettings.upkeep.interviewBudget, projectRules: self.projectRulesText(next.project)), expecting: interviewerTurnKinds(next), files: new)
    }

    /// A click on a filled line of the panel. Never while the interviewer is writing (decision 14).
    func reopenFeatureLine(_ id: String, _ field: DeliverableField) {
        guard let d = featureDraft(id), !d.locked, featureWork[id] == nil, d.interviewStarted else { return }
        var cleared: DeliverableField?
        changeFeature(id) { cleared = $0.reopen(field: field, now: Date()) }
        guard cleared != nil, let next = featureDraft(id) else { return }
        lockProposals[id] = nil
        if sample { sampleReopened[id] = field }
        let new = next.unsent(for: .interviewer)
        interview(id, prompt: interviewerTurn(reopen: field, newFiles: new, draft: next, budget: self.appSettings.upkeep.interviewBudget, projectRules: self.projectRulesText(next.project)), expecting: interviewerTurnKinds(next), files: new)
    }

    /// On the lock card: something he still wants settled before the lock. Kept on the draft, so the proposal that answers it
    /// may change lines he answered before (`FeatureDraft.more`).
    func oneMoreThing(_ id: String, _ text: String) {
        guard let d = featureDraft(id), !d.locked, featureWork[id] == nil else { return }
        var taken = false
        changeFeature(id) { taken = $0.more(text, now: Date()) }
        guard taken, let next = featureDraft(id), let more = next.oneMoreThing else { return }
        lockProposals[id] = nil
        let new = next.unsent(for: .interviewer)
        interview(id, prompt: interviewerTurn(more: more, newFiles: new, draft: next, budget: self.appSettings.upkeep.interviewBudget, projectRules: self.projectRulesText(next.project)), expecting: interviewerTurnKinds(next), files: new)
    }

    private func featureInterviewerPrompt(_ draft: FeatureDraft, description: String, resuming: Bool = false) -> String {
        let clones = featureDraft(draft.id)?.sessionClones
        let repos = clones?.key.repos ?? sessionCloneRepos(step: step9(draft.project))
        return interviewerPrompt(project: draft.project, description: description, attachments: draft.attachments,
                          repos: repos, history: history(draft.project), files: draft.files,
                          stages: draft.deliverable.stages, budget: appSettings.upkeep.interviewBudget, language: draft.outputLanguage,
                          projectRules: projectRulesText(draft.project), questionLimit: draft.questionLimit, resuming: resuming,
                          clonePaths: clones?.paths ?? [])
    }

    /// One turn with the interviewer, carrying `files` (named in `prompt`). After `started` it asks for the first question straight away,
    /// with any file he attached meanwhile.
    private func interview(_ id: String, prompt: @autoclosure @escaping @MainActor () -> String, expecting: Set<String>, files: [FeatureFile] = []) {
        work(id, String(localized: "The interviewer is reading the code", table: "AppMessages", bundle: .cherry)) {
            try await self.prepareFeatureClones(id, for: .interview)
            let lines = expecting.contains("started") ? [] : sessionCloneLines(paths: self.featureDraft(id)?.sessionClones?.paths ?? [])
            let reply = try await self.ask(.interviewer, for: id, prompt: (lines + [prompt()]).joined(separator: "\n"),
                                           expecting: expecting, files: files)
            guard self.take(reply, for: id), case .started = reply, let d = self.featureDraft(id) else { return }
            let new = d.unsent(for: .interviewer)
            let first = try await self.ask(.interviewer, for: id, prompt: interviewerTurn(newFiles: new, draft: d, budget: self.appSettings.upkeep.interviewBudget, projectRules: self.projectRulesText(d.project)), expecting: interviewerTurnKinds(d), files: new)
            self.take(first, for: id)
        }
    }

    /// Applies a reply unless he changed the draft since it was asked for. The revision is read when the turn was sent, see `ask`.
    @discardableResult private func take(_ reply: FeatureReply, for id: String, updating update: (inout FeatureDraft) -> Void = { _ in }) -> Bool {
        let revision = askedAt[id] ?? -1
        var applied = false
        changeFeature(id) {
            applied = $0.apply(reply, revision: revision, now: Date())
            if applied { update(&$0) }
        }
        if applied, case .proposeLock(let p) = reply { lockProposals[id] = p }
        if applied, case .plan = reply { addStageCards(id) }
        return applied
    }
    @ObservationIgnored private var askedAt: [String: Int] = [:] // the draft's revision when the last turn was sent

    /// Locks the deliverable, under his name for the feature if he changed it, and starts planning. `enough` fills open lines as marked defaults.
    /// The interviewer's proposal was already merged into the draft by `apply` when it came (`take`).
    func lockFeature(_ id: String, name: String? = nil, enough: Bool = false) {
        guard var d = featureDraft(id), !d.locked, featureWork[id] == nil, d.interviewStarted else { return } // CF-211: not before the interviewer's first reply
        let now = Date()
        if enough { d.enough(now: now) }
        let wanted = (name ?? d.deliverable.feature).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { featureProblems[id] = String(localized: "Give the feature a name first.", table: "AppMessages", bundle: .cherry); return }
        let taken = book.deliverables.filter { $0.project == d.project }.map(\.feature) + boardCards.features(project: d.project)
        guard d.rename(feature: wanted, existing: taken, now: now) else { featureProblems[id] = String(localized: "\(d.project) already has a feature called \(wanted). Choose another name.", table: "AppMessages", bundle: .cherry); return }
        d.lock(now: now)
        lockProposals[id] = nil
        featureProblems[id] = nil
        editFeatureDrafts { $0.save(d) }
        vaultAdd(lockEvent(project: d.project, feature: d.deliverable.feature, draft: d.id, at: now))
        planFeature(id)
    }

    // Planning

    /// Research, then the cards, then the check and the estimate (R76.a).
    private func planFeature(_ id: String) {
        work(id, String(localized: "Researching current practice", table: "AppMessages", bundle: .cherry)) {
            guard let d = self.featureDraft(id) else { return }
            self.step(id, .research, round: 0)
            let repos = self.featureRepos(d.project)
            let research = try await self.ask(.researcher, for: id, prompt: researcherPrompt(deliverable: d.deliverable, repos: repos, files: d.files, language: d.outputLanguage), expecting: FeatureReplyKind.research, fresh: true, files: d.files)
            self.settle(.researcher, of: id)
            guard self.take(research, for: id) else { return }
            try await self.writeCards(id)
        }
    }

    /// The planner's first plan from the locked deliverable and the research so far, then the check.
    private func featurePlannerPrompt(_ d: FeatureDraft, revising: Bool = false) -> String {
        plannerPrompt(project: d.project, deliverable: d.deliverable, research: d.plan?.research ?? [], repos: featureRepos(d.project),
                      existing: openCards(d.project), history: pastHistory(d.project), files: d.files, language: d.outputLanguage,
                      projectRules: projectRulesText(d.project), revising: revising,
                      clonePaths: featureDraft(d.id)?.sessionClones?.paths ?? [])
    }

    private func writeCards(_ id: String) async throws {
        guard let d = featureDraft(id) else { return }
        let notes = d.plan?.research ?? []
        featureWork[id] = String(localized: "Writing the cards", table: "AppMessages", bundle: .cherry)
        step(id, .cards, round: 0)
        try await prepareFeatureClones(id, for: .planner)
        let prompt = featurePlannerPrompt(d)
        guard take(try await ask(.planner, for: id, prompt: prompt, expecting: FeatureReplyKind.plan, fresh: true, files: d.files), for: id) else { return }
        if !notes.isEmpty, featureDraft(id)?.plan?.research.isEmpty == true { changeFeature(id) { $0.plan?.research = notes } }
        try await check(id)
    }

    /// Words in the review go to the planner; then the check and the estimate run again (decision 16).
    func askForPlanChange(_ id: String, _ request: String) {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let d = featureDraft(id), d.phase == .review, featureWork[id] == nil else { return }
        work(id, String(localized: "The planner is changing the plan", table: "AppMessages", bundle: .cherry)) {
            self.step(id, .cards, round: 0)
            self.changeFeature(id) { $0.phase = .cards }
            try await self.prepareFeatureClones(id, for: .planner)
            var new = d.unsent(for: .planner) // files he attached since the planner last heard: they go with this request
            var prompt: String
            if d.threads[.planner] == nil { // its thread was settled or lost: start again with everything, every file included
                prompt = self.featurePlannerPrompt(d)
                    + "\n\n" + plannerRevision(request: text, plan: d.plan)
                new = d.files
            } else {
                let lines = sessionCloneLines(paths: self.featureDraft(id)?.sessionClones?.paths ?? [])
                let revision = plannerRevision(request: text, plan: d.plan, newFiles: new, projectRules: self.projectRulesText(d.project))
                prompt = (lines + [revision]).joined(separator: "\n")
            }
            let research = d.plan?.research ?? []
            guard self.take(try await self.ask(.planner, for: id, prompt: prompt, expecting: FeatureReplyKind.plan, files: new), for: id) else { return }
            self.changeFeature(id) { if $0.plan?.research.isEmpty == true { $0.plan?.research = research }; $0.plan?.checkChanges = [] }
            try await self.check(id)
        }
    }

    /// A fresh refuter checks the plan, with the blocking checks in code beside it. The planner fixes what they find, at most twice.
    /// Warnings stay in the review. What the refuter still finds after the last round stays on the plan as objections. Then the estimate.
    private func check(_ id: String) async throws {
        guard let initial = featureDraft(id), initial.plan != nil else { return }
        if initial.verification == nil {
            let restored = await recoverVerification(initial)
            try Task.checkCancellation()
            changeFeature(id) { $0.verification = restored ?? FeatureVerification() }
        }
        while let d = featureDraft(id), let plan = d.plan, let checkpoint = d.verification {
            step(id, .check, round: checkpoint.round)
            if let correction = checkpoint.correction {
                guard try await correctPlan(d, plan: plan, checkpoint: checkpoint, correction: correction) else { return }
                continue
            }
            featureWork[id] = checkpoint.round == 1
                ? String(localized: "Checking the plan", table: "AppMessages", bundle: .cherry)
                : String(localized: "Checking the fixed plan", table: "AppMessages", bundle: .cherry)
            let reply = try await ask(.refuter, for: id, prompt: refuterPrompt(plan: plan, deliverable: d.deliverable, files: d.files, language: d.outputLanguage),
                                      expecting: FeatureReplyKind.verdict, fresh: true, files: d.files)
            guard case .verdict(let verdict) = reply, let checked = featureDraft(id) else { return }
            let correction = verificationCorrection(verdict, draft: checked)
            let revise = !correction.findings.isEmpty && checkpoint.round < FeatureVerification.lastRound
            guard take(reply, for: id, updating: {
                $0.verification = revise ? FeatureVerification(round: checkpoint.round, correction: correction) : nil
                $0.phase = revise ? .cards : .review
            }) else { return }
            settle(.refuter, of: id)
        }
        if featureDraft(id)?.phase == .review { try await estimate(id) }
    }

    private func correctPlan(_ draft: FeatureDraft, plan: FeaturePlan, checkpoint: FeatureVerification,
                             correction: FeatureVerification.Correction) async throws -> Bool {
        featureWork[draft.id] = String(localized: "Fixing what the check found", table: "AppMessages", bundle: .cherry)
        var editable = plan
        editable.cards = plan.cards.filter { $0.stage == nil && $0.promotes == nil }
        try await prepareFeatureClones(draft.id, for: .planner)
        let prompt = featurePlannerPrompt(draft, revising: true) + "\n\n" + plannerRevision(findings: correction.findings, plan: editable)
        let chain = modelChain(.planner, settings: appSettings, project: step9(draft.project), repo: nil)
        let pick = chain.first { $0.provider == draft.threadProviders[.planner] }
        let reply = try await ask(.planner, for: draft.id, prompt: prompt, expecting: FeatureReplyKind.plan, fresh: true,
                                  files: draft.files, startingModel: pick)
        return take(reply, for: draft.id, updating: { revised in
            revised.verification = FeatureVerification(round: checkpoint.round + 1)
            let changes = revised.plan?.checkChanges ?? []
            revised.plan?.checkChanges = plan.checkChanges + (changes.isEmpty ? correction.displayedFindings.map { finding in
                finding.card.map { "\($0): \(finding.problem)" } ?? finding.problem
            } : changes)
        })
    }

    /// Older drafts may already be waiting for a correction. Use the saved verifier reply rather than asking it to check again.
    private func recoverVerification(_ draft: FeatureDraft) async -> FeatureVerification? {
        guard !sample, draft.phase == .cards, let planner = draft.threads[.planner], let refuter = draft.threads[.refuter],
              let talk = await readTalk(planner), let round = unfinishedVerificationRound(talk),
              let answer = await readTalk(refuter)?.turns.last?.answer,
              case .success(.verdict(let verdict)) = parseFeatureReply(answer, expecting: FeatureReplyKind.verdict) else { return nil }
        let correction = verificationCorrection(verdict, draft: draft)
        guard !correction.findings.isEmpty else { return nil }
        return FeatureVerification(round: round, correction: correction)
    }

    private func verificationCorrection(_ verdict: RefuterVerdict, draft: FeatureDraft) -> FeatureVerification.Correction {
        let found = withCoreText({ key, _ in key }) { blockingProblems(planProblems(draft)) }
        let shown = inFeatureLanguage(draft.outputLanguage, translations: Localization.coreTextHook(for: draft.outputLanguage)) {
            blockingProblems(planProblems(draft))
        }
        func findings(_ problems: [PlanProblem]) -> [RefuterVerdict.Finding] {
            verdict.findings + problems.map { .init(card: $0.card, problem: $0.message) }
        }
        return FeatureVerification.Correction(findings: findings(found), displayedFindings: findings(shown))
    }

    /// A's estimate from past cards; the review comes next.
    private func estimate(_ id: String) async throws {
        featureWork[id] = String(localized: "Estimating from past cards", table: "AppMessages", bundle: .cherry)
        step(id, .estimate)
        guard let d = featureDraft(id), let plan = d.plan else { return }
        let history = pastHistory(d.project), calibration = calibration, seed = seed(id)
        let estimate = await Task.detached { estimateFeature(plan, history: history, calibration: calibration, seed: seed) }.value
        if sample { try await Task.sleep(for: .seconds(1.5)) } // so the sample's checklist shows this step too
        try Task.checkCancellation()
        changeFeature(id) { $0.estimate = estimate; $0.phase = .review }
        planReady(id)
    }

    /// A notification when the plan reaches review while its flow is not on screen.
    private func planReady(_ id: String) {
        guard let d = featureDraft(id), !(featureOpen && featureShown == id && NSApp.isActive) else { return }
        let title = d.deliverable.feature.isEmpty ? String(localized: "The plan is ready for review", table: "AppMessages", bundle: .cherry) : String(localized: "\(d.deliverable.feature) is ready for review", table: "AppMessages", bundle: .cherry)
        let cards = d.plan?.cards.count ?? 0
        let body = String(localized: "\(d.project), \(cards) cards", table: "AppMessages", bundle: .cherry) + (d.estimate.map { ". " + estimateSentence($0) } ?? "")
        if sample { say(String(localized: "Sample board: a notification would say \"\(title)\"", table: "AppMessages", bundle: .cherry)); return }
        notifier?.show(CherryCore.Alert(id: "plan-\(id)", kind: .plan, title: title, body: body, card: id))
    }

    /// "Back to the deliverable" in the review: the lock card again, with every answer and the panel's lines to reopen.
    /// The plan and its estimate go, since they were made from the deliverable as it was; locking again plans afresh.
    func backToDeliverable(_ id: String) {
        guard featureWork[id] == nil, let d = featureDraft(id), d.locked, d.phase != .created else { return }
        var unlocked = false
        changeFeature(id) { unlocked = $0.unlock(now: Date()) }
        guard unlocked, let next = featureDraft(id) else { return }
        settle(.planner, of: id)
        featureStep[id] = nil; featureRound[id] = nil; featureFocus[id] = nil; featureProblems[id] = nil
        lockProposals[id] = next.deliverable
    }

    /// His own text for one card. The checks in code run on it as he types, in the review.
    func editFeatureCard(_ id: String, ref: String, desc: String) {
        guard featureWork[id] == nil, featureDraft(id)?.phase == .review else { return } // never once created
        changeFeature(id) { d in
            guard let i = d.plan?.cards.firstIndex(where: { $0.ref == ref }) else { return }
            d.plan?.cards[i].desc = desc
            d.revision += 1
            d.touchedAt = Date()
        }
        if featureFocus[id] == ref { featureFocus[id] = nil }
    }

    /// What B's checks find. Blocking ones keep the plan from being created; the others are warnings ("May need a person").
    func planProblems(_ d: FeatureDraft, plan: FeaturePlan? = nil) -> [PlanProblem] {
        FlyProbe.tally("planProblems")
        guard let plan = plan ?? d.plan else { return [] }
        let existing = Set(snapshot.tasks.flatMap { [$0.id, $0.shortLink] })
        return checkPlan(plan, deliverable: d.deliverable, project: d.project, repos: featureProjectRepos(d.project), existing: existing)
    }

    // Creating

    /// All or nothing (R76.b): every card in one CherryAgent call, then the deliverable. A refusal creates nothing and reopens the plan on that card.
    func createFeature(_ id: String) async -> Bool {
        guard let d = featureDraft(id), let plan = d.plan, d.phase == .review, featureWork[id] == nil, blockingProblems(planProblems(d)).isEmpty else { return false }
        featureWork[id] = Self.creatingCards
        featureProblems[id] = nil
        defer { featureWork[id] = nil }
        let byRef = Dictionary(plan.cards.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        let cards = orderForCreation(plan).compactMap { byRef[$0] }.map { NewFeatureCard(ref: $0.ref, title: $0.title, desc: $0.desc, list: .toDo) }
        var created: [String: String] = [:]
        if sample {
            try? await Task.sleep(for: .seconds(1))
            for (i, c) in cards.enumerated() { created[c.ref] = "CF-\(901 + i)" }
        } else {
            let r = await Web.load(CherryWriter().createFeature(cards: cards))
            switch decodeFeatureCreation(r.data) {
            case .created(let ids) where r.status == 200: created = ids
            case .refused(let card, let message):
                featureProblems[id] = String(localized: "Nothing was created.", table: "AppMessages", bundle: .cherry) + " " + (card.map { "\($0): " } ?? "") + message
                if let card { featureFocus[id] = card }
                return false
            default:
                featureProblems[id] = String(localized: "Nothing was created, as far as Cherry Flow can tell. \(agentError(r)) Look at To Do before you try again.", table: "AppMessages", bundle: .cherry)
                return false
            }
        }
        changeFeature(id) { $0.markCreated(created, now: Date()) } // the ids are saved with the draft, so a restart still finds the rollout
        let cleanup = endFeatureClones(.planBecameCards(id), draft: d)
        say(String(localized: "Created \(created.count) cards in To Do", table: "AppMessages", bundle: .cherry))
        hurryTrello()
        saveCreatedFeature(id)
        _ = await cleanup?.value
        return true
    }

    /// The deliverable of a created feature. Its draft stays until it is saved, and this is tried again on every look at the board.
    /// While the flow shows it, the draft is put away only after the cards flew out (`showCreatedFeature`) or the flow closed.
    private func saveCreatedFeature(_ id: String) {
        guard let d = featureDraft(id), d.phase == .created else { return }
        if d.deliverableID == nil {
            if let existing = deliverableForDraft(d) {
                changeFeature(id) { $0.deliverableID = existing.id }
            } else {
                let rolloutCard = d.plan?.cards.first(where: \.isRollout)
                let onBoard = boardCards.of(project: d.project, feature: d.deliverable.feature).first { parseTitle($0.seen.title).title == rolloutCard.map { parseTitle($0.title).title } }?.id
                let rollout = rolloutCard.flatMap { d.created[$0.ref] } ?? onBoard
                let stageCards = Dictionary((d.plan?.cards ?? []).compactMap { c in c.stage.flatMap { k in d.created[c.ref].map { (k, $0) } } }, uniquingKeysWith: { a, _ in a })
                let deliverable = d.createdDeliverable(rollout: rollout, stageCards: stageCards, settings: projectBook.projects[d.project], at: Date())
                guard save(deliverable) else {
                    featureProblems[id] = String(localized: "The cards were created. The deliverable is not saved yet, because the board is being read or \(d.deliverable.feature) already has one. Cherry Flow tries again.", table: "AppMessages", bundle: .cherry)
                    return
                }
                changeFeature(id) { $0.deliverableID = deliverable.id }
                let made = orderForCreation(d.plan ?? FeaturePlan()).compactMap { ref in (d.plan?.cards.first { $0.ref == ref }).flatMap { c in d.created[ref].map { (id: $0, title: parseTitle(c.title).title, repo: c.repo) } } }
                vaultAdd(featureCreatedEvent(deliverable, cards: made, index: vaultIndex(d.project), at: Date()))
            }
        }
        featureProblems[id] = nil
        guard !(featureOpen && featureShown == id) else { return }
        for t in d.threads.values { settleHelper(t) }
        editFeatureDrafts { $0.remove(id) }
        deleteFeatureFiles(id) // the deliverable is saved, so its copies are not needed any more; archived drafts keep theirs
        if featureShown == id { featureShown = nil }
    }

    /// After the cards flew to To Do: the deliverable, now Planned. The draft is put away once its deliverable is saved.
    func showCreatedFeature() {
        featureOpen = false
        FlyProbe.toolbarShown()
        if let id = featureShown { saveCreatedFeature(id) }
        screen = .deliverables
    }

    // Attached files (decided 2026-12-09): copied into Cherry Flow's folder, given to the helpers by absolute path. Links stay links.

    /// Where one draft's copies live, beside the drafts file.
    private func featureFolder(_ draft: String) -> URL { featureFileFolder(base: AppModel.support, draft: draft) }

    /// Copies a file into the draft's folder (on the sample board the file itself is used, uncopied). Nil, with the reason in
    /// `featureFileProblems`, for a folder, a file over 25 MB, one attached already or one that can't be copied.
    func prepareFeatureFile(_ url: URL, draft: String, have: [FeatureFile]) -> FeatureFile? {
        let files = FileManager.default, name = url.lastPathComponent
        func refuse(_ why: String) -> FeatureFile? { featureFileProblems[draft] = why; return nil }
        guard let info = try? files.attributesOfItem(atPath: url.path) else { return refuse(String(localized: "\(name) could not be read.", table: "AppMessages", bundle: .cherry)) }
        if (info[.type] as? FileAttributeType) == .typeDirectory { return refuse(String(localized: "\(name) is a folder. Attach the files in it instead.", table: "AppMessages", bundle: .cherry)) }
        let bytes = (info[.size] as? NSNumber)?.int64Value ?? 0
        guard bytes <= featureFileLimit else { return refuse(String(localized: "\(name) is \(fileSize(bytes)). Files can be up to \(fileSize(featureFileLimit)); attach a smaller copy or the part that matters.", table: "AppMessages", bundle: .cherry)) }
        guard !have.contains(where: { $0.name == name && $0.bytes == bytes }) else { return refuse(String(localized: "\(name) is attached already.", table: "AppMessages", bundle: .cherry)) }
        featureFileProblems[draft] = nil
        if sample { return FeatureFile(name: name, path: url.path, bytes: bytes, addedAt: Date()) }
        let folder = featureFolder(draft)
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let taken = Set((try? files.contentsOfDirectory(atPath: folder.path)) ?? [])
            let copy = folder.appendingPathComponent(copyName(name, existing: taken))
            try files.copyItem(at: url, to: copy)
            return FeatureFile(name: name, path: copy.path, bytes: bytes, addedAt: Date())
        } catch {
            return refuse(String(localized: "\(name) could not be copied: \(error.localizedDescription)", table: "AppMessages", bundle: .cherry))
        }
    }

    /// Files and links dropped or picked in the interview or the review. A file goes to the helper working at that moment: the
    /// interviewer's next turn, or the planner's next request. Links (http, https) stay links.
    func attachToFeature(_ id: String, urls: [URL]) {
        guard let d = featureDraft(id), d.phase != .created else { return }
        let links = urls.filter { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }.map(\.absoluteString).filter { !d.attachments.contains($0) }
        if !links.isEmpty { changeKeepingTurn(id) { $0.attachments += links; $0.touchedAt = Date() } }
        for url in urls where url.isFileURL {
            guard let have = featureDraft(id)?.files, let file = prepareFeatureFile(url, draft: id, have: have) else { continue }
            var taken = false
            changeKeepingTurn(id) { taken = $0.attach(file, now: Date()) }
            if !taken { discardCopy(file) }
        }
    }

    /// The ✕ on a file's chip: no later prompt names it, and its copy is deleted.
    func detachFeatureFile(_ id: String, file: String) {
        guard let f = featureDraft(id)?.files.first(where: { $0.id == file }) else { return }
        var gone = false
        changeKeepingTurn(id) { gone = $0.detach(id: file, now: Date()) }
        guard gone else { return }
        featureUnread[id]?.removeAll { $0 == file }
        discardCopy(f)
    }

    /// Deletes a copy Cherry Flow made: never a file outside its own folder, so never one on the sample board.
    func discardCopy(_ f: FeatureFile) {
        let root = AppModel.support.appendingPathComponent("feature-files").path + "/"
        guard !sample, f.path.hasPrefix(root) else { return }
        try? FileManager.default.removeItem(atPath: f.path)
    }

    /// Deletes a draft's folder of copies, propagating errors other than a missing folder.
    private func removeFeatureFiles(_ draft: String) throws {
        guard !sample else { return }
        try deleteFeatureFileFolder(base: AppModel.support, draft: draft)
        featureUnread[draft] = nil
        featureFileProblems[draft] = nil
    }

    /// Deletes a draft's folder of copies.
    func deleteFeatureFiles(_ draft: String) {
        try? removeFeatureFiles(draft)
    }

    /// The helper who gets files now: the interviewer until the lock, the planner after.
    func fileReader(_ d: FeatureDraft) -> FeatureRole { d.phase == .deliverable && !d.locked ? .interviewer : .planner }

    /// Try again on "The helper couldn't open": those files go with the next turn of the helper working now.
    func resendUnreadFiles(_ id: String) {
        guard let d = featureDraft(id), let ids = featureUnread[id], !ids.isEmpty else { return }
        changeKeepingTurn(id) { $0.markUnsent(ids, for: self.fileReader(d), now: Date()) }
        featureUnread[id] = nil
    }

    /// Files attached in the review that the planner has not seen: "Ask the planner to use it" sends them with a default request.
    func filesWaitingForPlanner(_ d: FeatureDraft) -> [FeatureFile] { d.locked ? d.unsent(for: .planner) : [] }
    func askPlannerToUseFiles(_ id: String) { askForPlanChange(id, "Use the documents he just attached where they matter.") }

    /// A change to the files does not touch what a helper is answering, so a reply on its way still applies.
    private func changeKeepingTurn(_ id: String, _ edit: (inout FeatureDraft) -> Void) {
        let before = featureDraft(id)?.revision
        changeFeature(id, edit)
        if let before, askedAt[id] == before, let after = featureDraft(id)?.revision { askedAt[id] = after }
    }

    // Talking to the helpers

    /// Runs one piece of helper work on a draft. On failure it says why and leaves the draft as it was, to try again.
    private func work(_ id: String, _ doing: String, _ job: @escaping @MainActor () async throws -> Void) {
        guard featureWork[id] == nil else { return }
        let runID = UUID()
        featureWork[id] = doing
        featureProblems[id] = nil
        activeFeatureTaskIDs[id, default: []].insert(runID)
        featureTasks[id] = Task {
            await FeatureTask.$id.withValue(runID) {
                do { try await job() } catch is CancellationError {} catch { if !Task.isCancelled { featureProblems[id] = "\(error)" } }
            }
            activeFeatureTaskIDs[id]?.remove(runID)
            if activeFeatureTaskIDs[id]?.isEmpty == true { activeFeatureTaskIDs[id] = nil }
            deletionCancelledTasks.remove(runID)
            guard !Task.isCancelled else { return } // cancelled: `cancelFeatureWork` cleared it, and newer work may be running
            featureWork[id] = nil
            featureTasks[id] = nil
        }
    }

    /// A draft from an iPad idea sent without a project (CF-211): he picks one, the draft takes that project's stage defaults like
    /// one started here, and the interview starts.
    func pickFeatureProject(_ id: String, project: String) {
        guard let d = featureDraft(id), !d.interviewStarted, let project = knownProject(project) else { return }
        changeFeature(id) { $0.project = project; $0.deliverable.stages = defaultStageChoices(projectBook.projects[project]); applySinglePRDefault(&$0) }
        retryFeature(id)
    }

    /// The loaded board's project for this name (`matchProject`): exact first, else the only one matching ignoring case and accents.
    /// Nil when none or several match, so the picker asks.
    func knownProject(_ name: String) -> String? { matchProject(name, in: projectsWithAdded) }

    /// Starts again from where a draft stopped: a failed helper, or a restart of the app.
    func retryFeature(_ id: String) {
        guard let d = featureDraft(id), featureWork[id] == nil else { return }
        switch d.phase {
        case .deliverable:
            if !d.interviewStarted {
                // The project as the loaded board spells it, with its stage defaults; an iPad idea may name none, or one the board
                // doesn't have, and then the flow asks for one (pickFeatureProject).
                guard let project = knownProject(d.project) else { return }
                // CF-289: a draft not started yet also gets the single PR default here.
                if project != d.project || d.deliverable.stages == nil || d.deliverable.singlePR == nil {
                    changeFeature(id) { $0.project = project; if $0.deliverable.stages == nil { $0.deliverable.stages = defaultStageChoices(projectBook.projects[project]) }; applySinglePRDefault(&$0) }
                    retryFeature(id)
                    return
                }
                // An iPad idea may come with no text: its title is then what the interviewer starts from.
                let text = d.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? d.deliverable.feature : d.description
                interview(id, prompt: self.featureInterviewerPrompt(d, description: text),
                          expecting: FeatureReplyKind.interview.subtracting(turnKinds), files: d.files)
            } else if d.open == nil {
                let new = d.unsent(for: .interviewer)
                let budget = appSettings.upkeep.interviewBudget
                let rules = projectRulesText(d.project)
                let turn = d.oneMoreThing.map { interviewerTurn(more: $0, newFiles: new, draft: d, budget: budget, projectRules: rules) } ?? interviewerTurn(answer: d.answers.last, newFiles: new, draft: d, budget: budget, projectRules: rules)
                interview(id, prompt: turn, expecting: interviewerTurnKinds(d), files: new)
            }
        case .research: planFeature(id)
        case .cards, .check:
            if d.plan?.cards.isEmpty ?? true { work(id, String(localized: "Writing the cards", table: "AppMessages", bundle: .cherry)) { try await self.writeCards(id) } } // no plan yet: the planner's first prompt
            else { work(id, String(localized: "Checking the plan", table: "AppMessages", bundle: .cherry)) { try await self.check(id) } }
        case .review: if d.estimate == nil { work(id, String(localized: "Estimating from past cards", table: "AppMessages", bundle: .cherry)) { try await self.estimate(id) } }
        case .created: saveCreatedFeature(id)
        }
    }

    /// Sends one prompt to a role's thread, starting the thread when there is none (or `fresh`), and reads its reply.
    /// A reply that can't be read gets one retry with what was wrong with it.
    /// `files` are the attached files the prompt names: once the helper has answered they are marked as given to it, and any it says it
    /// could not open are shown with Try again.
    private func ask(_ role: FeatureRole, for id: String, prompt: String, expecting: Set<String>, fresh: Bool = false,
                     files: [FeatureFile] = [], startingModel: ModelPick? = nil) async throws -> FeatureReply {
        do {
            return try await featureTurn(role, for: id, prompt: prompt, expecting: expecting, fresh: fresh, files: files, model: startingModel)
        } catch let limit as FeatureQuotaLimit {
            try Task.checkCancellation()
            guard let draft = featureDraft(id) else { throw limit }
            let project = step9(draft.project)
            let provider = limit.provider ?? draft.threadProviders[role]
                ?? modelPick(role.modelRole, settings: appSettings, project: project, repo: nil)?.provider ?? "claudeAgent"
            markAppProviderDepleted(provider)
            guard let backup = availableAppBackup(role.modelRole, after: provider, project: project) else { throw limit }
            let resume: String
            switch role {
            case .interviewer where draft.interviewStarted:
                let start = featureInterviewerPrompt(draft, description: draft.description, resuming: true)
                resume = interviewerResume(draft, start: start, turn: prompt)
            case .planner where !fresh && draft.threads[role] != nil:
                resume = featurePlannerPrompt(draft) + "\n\n" + prompt
            default:
                resume = prompt
            }
            do {
                return try await featureTurn(role, for: id, prompt: resume, expecting: expecting, fresh: true, files: draft.files, model: backup)
            } catch let backupLimit as FeatureQuotaLimit {
                markAppProviderDepleted(backupLimit.provider ?? backup.provider)
                throw backupLimit
            }
        }
    }

    private struct FeatureQuotaLimit: Error, CustomStringConvertible {
        var provider: String? = nil
        var description: String { String(localized: "The helper stopped before it answered. Ask again, or look at it in T3.", table: "Decisions", bundle: .cherry) }
    }

    private func featureTurn(_ role: FeatureRole, for id: String, prompt: String, expecting: Set<String>, fresh: Bool,
                             files: [FeatureFile], model: ModelPick? = nil) async throws -> FeatureReply {
        guard let draft = featureDraft(id) else { throw Problem(description: String(localized: "The draft is gone", table: "AppMessages", bundle: .cherry)) }
        askedAt[id] = draft.revision
        if sample {
            try? await Task.sleep(for: .seconds(role == .interviewer ? 1.2 : 2.5))
            try Task.checkCancellation()
            let reopened = sampleReopened.removeValue(forKey: id)
            let reply = SampleFeature.reply(role, draft: draft, expecting: expecting, reopened: reopened, repo: featureRepos(draft.project).first ?? "acme/app")
            received(files, by: role, for: id, couldNotRead: SampleFeature.couldNotRead(files))
            return reply
        }
        guard let helper else { throw Problem(description: String(localized: "The dispatcher's settings could not be read", table: "AppMessages", bundle: .cherry)) }
        guard let repo = featureRepos(draft.project).first(where: { helper.repos[$0] != nil }) else { throw Problem(description: String(localized: "The dispatcher has no T3 project for the repos of \(draft.project)", table: "AppMessages", bundle: .cherry)) }
        guard let node = Node.find(dispatcher: folder) else { throw Problem(description: String(localized: "The node command was not found", table: "AppMessages", bundle: .cherry)) }
        let previous = draft.threads[role]
        let provider = draft.threadProviders[role]
        let backup = availableAppBackup(role.modelRole, after: provider, project: step9(draft.project))
        let priorTalk: HelperTalk?
        if let previous, !fresh || (model == nil && backup != nil) {
            priorTalk = await readTalk(previous)
            if cancelledForDeletion(id) { settleHelper(previous); throw CancellationError() }
            try Task.checkCancellation()
        } else { priorTalk = nil }
        if backup != nil, priorTalk?.hitQuotaLimit == true { throw FeatureQuotaLimit(provider: provider) }

        let thread: String, turn: Int
        if !fresh, let t = previous {
            guard let talk = priorTalk else { throw Problem(description: String(localized: "The \(role.displayName)'s thread could not be read in T3, so its answer could not be told apart from the last one.", table: "AppMessages", bundle: .cherry)) }
            turn = talk.turns.count + 1
            do { _ = try await node.run(prompt: prompt) { helperSend(helper, thread: t, promptFile: $0) } }
            catch where isQuotaProblem("\(error)") { throw FeatureQuotaLimit(provider: provider) }
            if cancelledForDeletion(id) { settleHelper(t); throw CancellationError() }
            try Task.checkCancellation()
            thread = t
        } else {
            let name = draft.deliverable.feature.isEmpty ? String(draft.description.prefix(40)) : draft.deliverable.feature
            guard featureStart(helper, role: role, repo: repo, title: name, promptFile: "") != nil else { throw Problem(description: String(localized: "The dispatcher has no T3 project for \(repo)", table: "AppMessages", bundle: .cherry)) }
            let pick = model ?? appPick(role.modelRole, repo: repo, project: draft.project)
            let said: String
            do { said = try await node.run(prompt: prompt) { featureStart(helper, role: role, repo: repo, title: name, promptFile: $0, pick: pick) ?? [] } }
            catch where isQuotaProblem("\(error)") { throw FeatureQuotaLimit(provider: pick?.provider ?? "claudeAgent") }
            guard let t = startedThread(said) else { throw Problem(description: String(localized: "T3 did not name the new thread", table: "AppMessages", bundle: .cherry)) }
            if cancelledForDeletion(id) { settleHelper(t); throw CancellationError() }
            guard var saved = featureDraft(id) else { settleHelper(t); throw CancellationError() }
            saved.threads[role] = t
            saved.threadProviders[role] = pick?.provider ?? "claudeAgent"
            var next = featureDrafts
            next.save(saved)
            do { try commitFeatureDrafts(next) }
            catch { settleHelper(t); throw error }
            if let previous { settleHelper(previous) }
            try Task.checkCancellation()
            thread = t; turn = 1
        }
        let answer = try await featureAnswer(in: thread, turn: turn, detectQuota: true)
        if cancelledForDeletion(id) { settleHelper(thread); throw CancellationError() }
        try Task.checkCancellation()
        switch parseFeatureReply(answer, expecting: expecting) {
        case .success(let reply):
            received(files, by: role, for: id, couldNotRead: parseCouldNotRead(answer))
            return reply
        case .failure(let problem):
            do { _ = try await node.run(prompt: retryPrompt(problem)) { helperSend(helper, thread: thread, promptFile: $0) } }
            catch where isQuotaProblem("\(error)") { throw FeatureQuotaLimit() }
            if cancelledForDeletion(id) { settleHelper(thread); throw CancellationError() }
            try Task.checkCancellation()
            let second = try await featureAnswer(in: thread, turn: turn + 1, detectQuota: true)
            if cancelledForDeletion(id) { settleHelper(thread); throw CancellationError() }
            try Task.checkCancellation()
            switch parseFeatureReply(second, expecting: expecting) {
            case .success(let reply):
                received(files, by: role, for: id, couldNotRead: parseCouldNotRead(second) + parseCouldNotRead(answer))
                return reply
            case .failure(let again): throw Problem(description: String(localized: "The \(role.displayName) answered twice in a way Cherry Flow could not read: \(again.message)", table: "AppMessages", bundle: .cherry))
            }
        }
    }

    /// The helper answered a prompt that named `files`: they are its now. Those it could not open are kept for the amber line.
    private func received(_ files: [FeatureFile], by role: FeatureRole, for id: String, couldNotRead: [String]) {
        guard !files.isEmpty, let d = featureDraft(id) else { return }
        changeKeepingTurn(id) { $0.markSent(files.map(\.id), to: role, now: Date()) }
        let unread = d.files(named: couldNotRead).map(\.id).filter { f in files.contains { $0.id == f } }
        if !unread.isEmpty { featureUnread[id] = Array(Set(featureUnread[id] ?? []).union(unread)).sorted() }
    }

    func readTalk(_ thread: String) async -> HelperTalk? {
        if t3Token == nil { t3Token = try? await Keychain.read(service: "cherry-flow", account: "t3-token") }
        guard let token = t3Token, let runtime = T3.runtime(), let base = try? t3BaseURL(runtimeJSON: runtime) else { return nil }
        let r = await Web.load(t3ThreadRequest(base: base, token: token, thread: thread)), data = r.data
        guard r.status == 200 else { return nil }
        return await Task.detached(operation: { decodeTalk(data) }).value
    }

    /// Waits for the answer to the thread's `turn`th message. Gives up as `answer(in:)` does.
    func featureAnswer(in thread: String, turn: Int, detectQuota: Bool = false, waiting: ((String?) -> Void)? = nil) async throws -> String {
        let begun = Date()
        var lastRead = Date()
        while Date().timeIntervalSince(begun) < 1800 {
            try await Task.sleep(for: .seconds(4)) // throws when he cancels
            if let talk = await readTalk(thread) {
                lastRead = Date()
                waiting?(talk.waitingFor) // T3 asks a person (an approval, a question): say so instead of "thinking"
                if detectQuota, talk.turns.count >= turn, talk.hitQuotaLimit { throw FeatureQuotaLimit() }
                if talk.turns.count >= turn, !talk.working {
                    if let answer = talk.turns.last?.answer { return answer }
                    if Date().timeIntervalSince(begun) > 30 { throw Problem(description: talk.problem ?? String(localized: "The helper gave no answer.", table: "AppMessages", bundle: .cherry)) }
                }
            }
            if Date().timeIntervalSince(lastRead) > 300 { throw Problem(description: String(localized: "The helper's answer could not be read in T3.", table: "AppMessages", bundle: .cherry)) }
        }
        throw Problem(description: String(localized: "The helper took longer than half an hour. Look at it in T3.", table: "AppMessages", bundle: .cherry))
    }

    private func settle(_ role: FeatureRole, of id: String) { if !sample, let t = featureDraft(id)?.threads[role] { settleHelper(t) } }

    /// Past deliverables, complaints and answered questions of the project, as material for the helpers (decision 22).
    private func history(_ project: String) -> String {
        let cards = projectCards(project)
        var answers: [String: String] = [:] // his answer to a card's open question: his latest comment on it
        for c in cards where c.desc.contains("[NEEDS CLARIFICATION") {
            if let mine = comments[c.id]?.filter({ !$0.text.hasPrefix("Dispatcher") }).max(by: { $0.at < $1.at }) { answers[c.id] = mine.text }
        }
        return featureHistory(deliverables: book.deliverables, cards: cards, answers: answers, project: project, repos: Set(featureRepos(project)))
    }

    private func projectCards(_ project: String) -> [TrelloCard] {
        let ids = Set(snapshot.tasks.filter { $0.project == project }.map(\.id))
        return (trello.value ?? []).flatMap(\.cards).filter { ids.contains($0.id) }
    }

    private func openCards(_ project: String) -> [String] {
        snapshot.tasks.filter { $0.project == project && ![.done, .discarded].contains($0.list) }.prefix(60).map { "\($0.id) \($0.title)" }
    }

    /// The project's cards as history for the estimate. The last fallback is all of what is given, so only this project's.
    private func pastHistory(_ project: String) -> [PastCard] {
        pastCards(events: files.value?.events ?? [], cards: projectCards(project), now: Date())
    }

    /// The same draft always gets the same estimate.
    private func seed(_ text: String) -> UInt64 { text.utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 } }

    /// At acceptance the miss is recorded, and corrects later estimates for that repo (decision 10).
    func recordCalibration(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }), d.status == .accepted, let data = files.value else { return }
        guard let s = d.calibrationSample(dispatcher: data) else { return }
        guard calibration.record(deliverable: d.id, repo: s.repo, estimated: s.estimated, actual: s.actual), !sample else { return } // once per deliverable
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(calibration).write(to: calibrationFile, options: .atomic)
    }

    /// "estimated 6–9 h, now 7 h, between p50 and p85" for a deliverable planned here; only the estimate before anything started.
    func estimateLine(_ d: Deliverable) -> String? {
        guard let e = d.estimate else { return nil }
        let events = files.value?.events ?? []
        if let took = d.elapsed(now: d.acceptedAt ?? now, events: events) { return landed(actual: took.total, estimate: e) }
        return d.estimateLine(now: now, events: events)
    }
}

// MARK: - Step 8: project vaults and staged deliverables

/// "Create private repo <owner>/<project>-vault?", asked once per project.
struct RepoOffer: Identifiable, Equatable {
    var project: String
    var owner: String
    var id: String { project }
}

#if os(macOS)
/// Reads and writes inside NSFileCoordinator, so iCloud and Obsidian see each change whole.
struct CoordinatedVaultFiles: VaultFileSystem {
    let plain = LocalVaultFiles()
    func read(_ url: URL) throws -> VaultFile? {
        var out: VaultFile?, failure: Error?, coordination: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordination) { u in
            do { out = try plain.read(u) } catch { failure = error }
        }
        if let e = coordination ?? failure { throw e }
        return out
    }
    func replace(_ url: URL, with text: String, expecting: VaultFile?) throws -> Bool {
        var done = false, failure: Error?, coordination: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordination) { u in
            do { done = try plain.replace(u, with: text, expecting: expecting) } catch { failure = error }
        }
        if let e = coordination ?? failure { throw e }
        return done
    }
    func createFolder(_ url: URL) throws { try plain.createFolder(url) }
}
#endif

extension AppModel {
    static var vaultRoot: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Cherry Flow Vaults", isDirectory: true) }
    private var projectsFile: URL { AppModel.support.appendingPathComponent("projects.json") }

    /// GUI apps get a short PATH; git and gh live in Homebrew's folders.
    static var toolRunner: ProcessRunner { // also used by AppModel+SinglePR14.swift
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        return ProcessRunner(environment: env)
    }

    fileprivate func startVaults() {
        if let data = try? Data(contentsOf: projectsFile) {
            if let saved = try? JSONDecoder().decode(ProjectBook.self, from: data) {
                projectBook = saved
                if let migrated = migrateLoadedProjectRepos(at: projectsFile) { projectBook = migrated }
            } else {
                settingsFileProblem = keptAside(projectsFile)
            }
        }
        loadAppSettings()
        #if os(macOS)
        let files: any VaultFileSystem = CoordinatedVaultFiles()
        #else
        let files: any VaultFileSystem = LocalVaultFiles()
        #endif
        let sync = VaultSync(root: AppModel.vaultRoot, file: AppModel.support.appendingPathComponent("vault-sync.json"), fs: files, runner: AppModel.toolRunner)
        vaultSync = sync
        // At quit: one last push, given a few seconds.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            let done = DispatchSemaphore(value: 0)
            Task.detached { _ = await sync.drain(now: Date(), jitter: 0); _ = await sync.push(now: Date(), force: true); done.signal() }
            _ = done.wait(timeout: .now() + 8)
        }
    }

    func setProjectSettings(_ project: String, _ settings: ProjectSettings) {
        projectBook.projects[project] = settings
        guard !sample else { return }
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(projectBook).write(to: projectsFile, options: .atomic)
    }
    func persistProjectSettings(_ project: String, _ settings: ProjectSettings) throws {
        var next = projectBook
        next.projects[project] = settings
        try FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: projectsFile, options: .atomic)
        projectBook = next
    }

    /// Step 9: a renamed project's entry goes; `moveProjectSettings` puts it under the new name.
    func removeProjectSettings(_ project: String) { projectBook.projects[project] = nil }
    func projectSettings(_ project: String) -> ProjectSettings { projectBook.projects[project] ?? ProjectSettings(stages: [.prod]) }
    /// Every project the board knows, for Settings.
    var knownProjects: [String] { Array(Set(snapshot.tasks.map(\.project)).union(projectBook.projects.keys)).filter { $0 != "Other" }.sorted() }

    /// Off the main actor: new events from the board, then write, commit and (every 5 minutes) push.
    private func syncVaults(initialVersion: Int?) {
        guard !sample, let sync = vaultSync, !vaultBusy, let lists = trello.value, let data = files.value, canEditDeliverables else { return }
        vaultBusy = true
        let cards = boardCards, deliverables = book.deliverables
        let inputs = initialVersion == nil ? Self.vaultInputs(lists, data, cards, deliverables) : nil
        let features = Dictionary(grouping: book.deliverables, by: \.project).mapValues { ds in ds.map { VaultIndexFeature(name: $0.feature, status: $0.stageLine ?? $0.status.rawValue) } }
        let known = Array(Set(snapshot.tasks.map(\.project)).subtracting(["Other", ""]))
        let folders = vaultFolders(), syncSettings = appSettings.vaultSync
        Task {
            let prepared: [VaultCardInput]
            if let inputs { prepared = inputs }
            else {
                prepared = await Task.detached { Self.vaultInputs(lists, data, cards, deliverables) }.value
                guard initialVersion.map(currentBoardRead) ?? true else { vaultBusy = false; return }
            }
            await sync.configure(folders: folders, settings: syncSettings)
            await sync.ensure(known)
            await sync.observe(prepared, features: features, now: Date())
            _ = await sync.drain(now: Date(), jitter: Double.random(in: 0...0.5))
            _ = await sync.push(now: Date())
            let status = await sync.status(), digests = await sync.takeDigests(), asked = await sync.state.askedRepo
            if status != vaultStatus { vaultStatus = status }
            vaultBusy = false
            offerRepo(status, asked: asked)
            if appSettings.vaultSync.digests { for card in digests { startDigest(card) } }
        }
    }

    nonisolated private static func vaultInputs(_ lists: [TrelloList], _ data: DispatcherData, _ cards: [FeatureCard], _ deliverables: [Deliverable]) -> [VaultCardInput] {
        let events = Dictionary(grouping: data.events, by: \.card)
        let features = Dictionary(cards.map { ($0.id, $0.feature) }, uniquingKeysWith: { a, _ in a })
        return lists.flatMap { l in
            l.cards.compactMap { c -> VaultCardInput? in
                let (project, title) = parseTitle(c.name)
                guard !project.isEmpty, project != "Other" else { return nil }
                let state = data.cards[c.id]
                let mine = ((events[c.id] ?? []) + (c.shortLink == c.id ? [] : events[c.shortLink] ?? [])).sorted { $0.at < $1.at }.map { PhaseEvent(at: $0.at, card: c.id, to: $0.to) }
                return VaultCardInput(id: c.id, project: project, title: title, feature: features[c.id] ?? nil, repo: repoLine(c.desc), pr: state?.pr?.absoluteString,
                                      phase: state?.phase, list: ListKind(listName: l.name), created: nil, started: state?.startedAt, done: state?.doneAt,
                                      head: state?.head, ledger: state?.ledger ?? [], events: mine,
                                      // The deliverable's language; with none, the vault writer reads the feature note in the vault it writes to.
                                      language: deliverableLanguage(name: features[c.id] ?? nil, project: project, deliverables: deliverables))
            }
        }
    }

    func vaultAdd(_ event: VaultEvent) {
        guard !sample, let sync = vaultSync else { return }
        Task { await sync.add(event) }
    }

    fileprivate func vaultIndex(_ project: String) -> [VaultIndexFeature] {
        book.deliverables.filter { $0.project == project }.map { VaultIndexFeature(name: $0.feature, status: $0.stageLine ?? $0.status.rawValue) }
    }

    fileprivate func vaultAnswer(card: String, title: String, text: String) {
        let project = snapshot.tasks.first { $0.id == card }?.project ?? parseTitle(title).project
        vaultAdd(answerEvent(project: project, card: card, option: text.split(whereSeparator: \.isNewline).first.map(String.init), text: text,
                             at: Date(), seq: Int(Date().timeIntervalSince1970)))
    }

    private func offerRepo(_ status: [VaultProjectStatus], asked: Set<String>) {
        guard repoOffer == nil, let s = status.first(where: { $0.repo == nil && !asked.contains($0.project) && FileManager.default.fileExists(atPath: $0.folder.appendingPathComponent(".git").path) }) else { return }
        let repos = snapshot.tasks.filter { $0.project == s.project }.compactMap(\.repo)
        repoOffer = RepoOffer(project: s.project, owner: vaultOwner(repos: repos, override: projectBook.projects[s.project]?.vaultOwner) ?? "")
    }

    /// His answer to "Create private repo?". No: the vault stays local and Settings can offer it again.
    func answerRepoOffer(create: Bool, owner: String) {
        guard let offer = repoOffer, let sync = vaultSync else { repoOffer = nil; return }
        repoOffer = nil
        let owner = owner.trimmingCharacters(in: .whitespaces)
        Task {
            guard create, !owner.isEmpty else { await sync.markAsked(offer.project); return }
            if let why = await sync.createRepo(project: offer.project, owner: owner) {
                say(String(localized: "The repo was not created, so the \(offer.project) vault stays on this Mac. GitHub said: \(why)", table: "AppMessages", bundle: .cherry))
            } else {
                say(String(localized: "Created the private repo \(owner)/\(vaultRepoName(project: offer.project)). The vault is pushed every 5 minutes.", table: "AppMessages", bundle: .cherry))
            }
            vaultStatus = await sync.status()
        }
    }
    /// From Settings: the offer again, for a vault with no repo.
    func offerRepoAgain(_ project: String) {
        let repos = snapshot.tasks.filter { $0.project == project }.compactMap(\.repo)
        repoOffer = RepoOffer(project: project, owner: vaultOwner(repos: repos, override: projectBook.projects[project]?.vaultOwner) ?? "")
    }

    /// R165: a short digest by Haiku, once per card done. A failure leaves the facts.
    private func startDigest(_ card: String) {
        guard let helper, let node = Node.find(dispatcher: folder), let c = trelloCard(card), digesting.insert(card).inserted,
              let repo = repoLine(c.desc), helper.repos[repo] != nil else { return }
        let (project, title) = parseTitle(c.name)
        let feature = boardCards.first { $0.id == card }?.feature ?? nil
        let known = deliverableLanguage(name: feature, project: project, deliverables: book.deliverables), sync = vaultSync
        let pr = files.value?.cards[card]?.pr?.absoluteString
        Task {
            defer { digesting.remove(card) }
            // With no deliverable, the feature note's `lang` in the vault the sync writes to, read off the main actor.
            var language = known ?? .en
            if known == nil, let feature, let sync {
                let url = await sync.folder(project).appendingPathComponent(featureNotePath(feature))
                let text = await Task.detached { try? LocalVaultFiles().read(url)?.text }.value
                language = featureLanguage(name: feature, deliverables: [], existingFeatureNote: text)
            }
            let facts = VaultCardFacts(id: card, project: project, title: title, feature: feature, repo: repo, pr: pr, phase: "done",
                                       created: nil, started: nil, done: nil, reviews: [], decisions: [], discarded: false, language: language)
            let prompt = digestPrompt(facts: facts, cardText: c.desc, language: language)
            guard let said = try? await withAppPick(.digest, repo: repo, project: project, { pick in try await node.run(prompt: prompt, { briefStart(helper, repo: repo, link: "\(c.shortLink) digest", promptFile: $0, pick: pick) ?? [] }) }),
                  let thread = startedThread(said) else { return }
            if let text = try? await answer(in: thread), !text.isEmpty {
                vaultAdd(VaultEvent(id: "\(card)/digest", project: project, message: "\(card): digest", changes: [.digest(card: card, text: digestText(text))], at: Date()))
            }
            settleHelper(thread)
        }
    }

    // MARK: Stages

    /// After the planner's cards: the stage and promote cards, from Cherry Flow's templates.
    fileprivate func addStageCards(_ id: String) {
        let settings = featureDraft(id).flatMap { projectBook.projects[$0.project] }
        changeFeature(id) { d in
            guard let p = d.plan, d.deliverable.stages != nil else { return }
            d.plan = withStages(p, deliverable: d.deliverable, project: d.project, settings: settings, language: d.outputLanguage)
        }
    }

    /// Where to open the stage waiting for him (its note's `Link:`), else the deliverable's own link.
    func openURL(_ d: Deliverable) -> URL? {
        if let card = d.awaiting?.card, let link = stageLinkIn(stageNote(card)), let url = URL(string: link), url.scheme != nil { return url }
        return d.url
    }
    /// The stage agent's note on the stage waiting for him: link, steps, pins, evidence.
    func stageEvidence(_ d: Deliverable) -> String? { d.awaiting?.card.map { stageNote($0).replacingOccurrences(of: "Builder | ", with: "") } }

    /// Every comment of a card that the app holds, oldest first, without exact duplicates.
    func cardComments(_ card: String) -> [TrelloComment] {
        mergedCardComments(comments[card] ?? [], details[card]?.comments ?? [])
    }

    /// Step 13: every comment text of a card that the app holds, oldest first.
    func cardTexts(_ card: String) -> [String] {
        cardComments(card).map(\.text)
    }

    /// The note the stage agent left on its card, which the dispatcher posts as `Builder | …`.
    func stageNote(_ card: String) -> String {
        let all = cardComments(card)
        return all.filter { $0.text.contains("Pinned:") || $0.text.contains("Link:") }.max { $0.at < $1.at }?.text ?? ""
    }

    /// Records a rollout answer confirmed by `AnswerSender` so it is followed, cached, and logged in the vault.
    func recordRolloutAnswer(card: String, title: String, text: String, window: AnswerWindow, from: String) {
        if folder == from {
            let entry = TrelloComment(at: Date(), text: text)
            sent[card] = FollowedAnswer(card: card, window: window, title: title, at: entry.at)
            noteSentComment(card, entry)
        }
        vaultAnswer(card: card, title: title, text: text)
        hurryTrello()
    }

    /// A comment this app just sent: kept with the card's comments, and shown at once in an open card panel (CF-412).
    func noteSentComment(_ card: String, _ entry: TrelloComment) {
        if !(comments[card] ?? []).contains(entry) { comments[card, default: []].append(entry) }
        commentsSeen[card] = nil
        detailReads.notePosted(entry, for: cardRelationsDraftKey(for: card))
        if openTask == card || details[card] != nil {
            var detail = details[card] ?? CardDetails(comments: [], hasReadComments: false)
            if !detail.comments.contains(entry) { detail.comments.insert(entry, at: 0) }
            keepDetails(card, detail)
        }
        hurryTrello()
    }

    /// CF-412: a card's comments as just read, kept so the release check sees its `Released:` line.
    func keepComments(_ card: String, _ fresh: [TrelloComment]) { comments[card] = fresh }

    /// CF-412: the board a release job came from; its line is only sent while that board is the one read.
    var releaseBoardKey: String {
        [folder, String(describing: store), trelloStore.map { String(describing: $0) } ?? "", trelloBoard ?? ""].joined(separator: "\n")
    }

    /// Refreshes through the panel reader when a rollout detects that its question changed.
    func refreshCardComments(_ card: String, comments fresh: [TrelloComment], source: UUID) {
        guard detailSource == source else { return }
        if onCherry { loadDetails(card, reopening: true) }
        else { keepComments(card, fresh) }
    }

    func postComment(_ card: String, _ text: String) async -> Bool {
        if sample { return true }
        let source = detailSource, store = store
        do {
            let t = try await trelloAccess()
            guard source == detailSource else { return false }
            let r = await Web.load(t.writer.comment(card: card, text: text), store: store)
            guard r.status == 200 else { say(r.status.map { String(localized: "Not sent to \(card): error \($0).", table: "AppMessages", bundle: .cherry) } ?? String(localized: "Not sent to \(card): no answer.", table: "AppMessages", bundle: .cherry)); return false }
            if source == detailSource {
                noteSentComment(card, (try? decodeComment(r.data)) ?? TrelloComment(at: Date(), text: text))
            }
            return true
        } catch { say(String(localized: "Not sent to \(card): \(String(describing: error)).", table: "AppMessages", bundle: .cherry)); return false }
    }

    /// "It's good" on a stage: the approval goes to its card with the pins the stage ran, then the deliverable records it.
    /// Step 12: the test panel passes the pins and link its plan showed, and his results line, written first in the vault event.
    func approveStage(_ id: String, results: String? = nil, pins planPins: [String]? = nil, link planLink: String? = nil) {
        guard let d = book.deliverables.first(where: { $0.id == id }), let stage = d.awaiting, let card = stage.card else { return }
        let rawNote = stageNote(card), pins = planPins ?? pinsIn(rawNote), link = planPins != nil ? planLink : stageLinkIn(rawNote)
        let note = stage.kind == .prod && d.isSinglePR ? withMergedLines(note: rawNote, comments: cardTexts(card)) : rawNote
        // Step 13: the record always says which code went to production.
        if let problem = prodApprovalProblem(stage.kind, pins: pins) { say(problem); return }
        Task {
            guard await postComment(card, stageApprovalAnswer(pins: pins)) else { return }
            edit { $0.approveStage(id, pins: pins, link: link, now: Date(), note: note.isEmpty ? nil : note) }
            notifier?.remove(["deliverable-\(id)"])
            guard let after = book.deliverables.first(where: { $0.id == id }) else { return }
            let text = results.map { [$0, shortPins(pins)] } ?? [pins.joined(separator: ", ")]
            vaultAdd(stageEvent(after, kind: stage.kind, approved: true, text: text.filter { !$0.isEmpty }.joined(separator: ". "), round: stage.round, at: Date(), cards: after.cardOrder))
            if after.acceptedAt != nil {
                recordCalibration(id)
                vaultAdd(inFeatureLanguage(after.outputLanguage, translations: Localization.coreTextHook(for: after.outputLanguage)) { acceptEvent(after, at: Date(), settings: projectBook.projects[after.project]) })
            }
            say(after.acceptedAt != nil ? String(localized: "\(after.name) shipped.", table: "AppMessages", bundle: .cherry) : String(localized: "\(stage.kind.rawValue.capitalized) approved. The next stage starts by itself.", table: "AppMessages", bundle: .cherry))
        }
    }

    /// "Something's wrong" on a stage: his words go to its card as a rejection, and a helper writes the fix card.
    /// `results` and `pins` (step 12): his results line and the pins he tested, written before his text in the vault event.
    func rejectStage(_ id: String, _ text: String, results: String? = nil, pins: [String] = [], stage explicit: Stage? = nil, answer explicitAnswer: String? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let d = book.deliverables.first(where: { $0.id == id }), let stage = explicit ?? d.awaiting, let card = stage.card else { return }
        if d.hasActiveFix {
            say(String(localized: "A fix is already under way for this deliverable. Wait for it before asking for more changes.", table: "SinglePRRollout", bundle: .cherry))
            return
        }
        Task {
            guard await postComment(card, explicitAnswer ?? stageRejectAnswer(text)) else { copy(text); return }
            finishStageRejection(id, text: text, stage: stage, results: results, pins: pins)
        }
    }

    /// Records a confirmed stage rejection in the book and vault, then asks the fix-card helper to write the fix.
    func finishStageRejection(_ id: String, text: String, stage: Stage, results: String? = nil, pins: [String] = []) {
        var saved = false
        edit { saved = $0.rejectStage(id, text: text, stage: stage.kind, now: Date()) }
        guard saved, let after = book.deliverables.first(where: { $0.id == id }) else { return }
        notifier?.remove(["deliverable-\(id)"])
        vaultAdd(stageEvent(after, kind: stage.kind, approved: false, text: [results ?? "", pins.isEmpty ? "" : shortPins(pins), text].filter { !$0.isEmpty }.joined(separator: ". "), round: stage.round, at: Date(), cards: after.cardOrder))
        askForFix(id)
    }

    /// On Cherry Flow the fix card is created at once in To Do, on the feature branch when there is a local stage or a single PR.
    fileprivate func createStageFix(_ id: String, _ fix: String) {
        guard onCherry, let d = book.deliverables.first(where: { $0.id == id }) else { return }
        let lines = fix.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let title = lines.first?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { return }
        var desc = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if desc.range(of: "(?m)^Topic:", options: .regularExpression) == nil { desc = "Topic: \(d.feature)\n" + desc }
        desc = settingBase(desc, to: stageFixBranch(d))
        Task { _ = await createTask(title: title, desc: desc, in: .toDo) }
    }

    /// R173: the fix is done, so the old stage cards go and every chosen stage starts again on fresh cards.
    fileprivate func restartStages(_ id: String) {
        guard onCherry, !sample, let d = book.deliverables.first(where: { $0.id == id }), let c = d.complaint, !starting.contains("restart-\(id)") else { return }
        guard let fix = d.cardOrder.first(where: { !c.cards.contains($0) }) else { return }
        restartStages(d, after: fix, why: "stages restarted after a fix", done: String(localized: "The fix is done: \(d.feature) starts again from its first stage.", table: "AppMessages", bundle: .cherry))
    }

    /// Step 13: "Test it again from local" after pins differ: no fix card, the first stage starts at once.
    func restartFromLocal(_ id: String) {
        guard onCherry, !sample, let d = book.deliverables.first(where: { $0.id == id }), !starting.contains("restart-\(id)") else { return }
        restartStages(d, after: nil, why: "stages restarted from local after pins differed", done: String(localized: "\(d.feature) starts again from its first stage.", table: "AppMessages", bundle: .cherry))
    }

    private func restartStages(_ d: Deliverable, after fix: String?, why: String, done: String) {
        let id = d.id
        starting.insert("restart-\(id)")
        let repos = Array(Set(d.cardOrder.compactMap { card in snapshot.tasks.first { $0.id == card }?.repo })).sorted()
        let main = repos.max { a, b in
            let ca = snapshot.tasks.filter { $0.repo == a && d.cardOrder.contains($0.id) }.count, cb = snapshot.tasks.filter { $0.repo == b && d.cardOrder.contains($0.id) }.count
            return ca != cb ? ca < cb : a > b
        } ?? ""
        let cards = restartCards(d, fix: fix, project: d.project, settings: projectBook.projects[d.project], repos: repos, main: main)
        let stale = d.staleStageCards
        Task {
            defer { starting.remove("restart-\(id)") }
            if !stale.isEmpty { _ = await Web.load(CherryWriter().discard(cards: stale)) }
            let r = await Web.load(CherryWriter().createFeature(cards: cards.map { NewFeatureCard(ref: $0.ref, title: $0.title, desc: $0.desc, list: .toDo) }))
            guard r.status == 200, case .created(let ids) = decodeFeatureCreation(r.data) else { jobProblems[id] = String(localized: "The stages could not start again: \(agentError(r))", table: "AppMessages", bundle: .cherry); return }
            let byKind = Dictionary(cards.compactMap { c in c.stage.flatMap { k in ids[c.ref].map { (k, $0) } } }, uniquingKeysWith: { a, _ in a })
            edit { $0.restartStages(id, cards: byKind) }
            if let after = book.deliverables.first(where: { $0.id == id }) {
                vaultAdd(VaultEvent(id: "stage/\(id)/restart/\(after.stages.first?.round ?? 2)", project: after.project, message: "\(after.feature): \(why)",
                                    changes: [.feature(featureFacts(after, cards: after.cardOrder))], at: Date()))
            }
            say(done)
            hurryTrello()
        }
    }
}

extension ListKind {
    /// The column's name as shown. `rawValue` stays the Trello list name the app reads and writes.
    var displayName: String {
        switch self {
        case .toDo: String(localized: "To Do", table: "AppMessages", bundle: .cherry)
        case .ready: String(localized: "Ready", table: "AppMessages", bundle: .cherry)
        case .building: String(localized: "Building", table: "AppMessages", bundle: .cherry)
        case .verifying: String(localized: "Verifying", table: "AppMessages", bundle: .cherry)
        case .needsYou: String(localized: "Needs you", table: "AppMessages", bundle: .cherry)
        case .done: String(localized: "Done", table: "AppMessages", bundle: .cherry)
        case .backlog: String(localized: "Backlog", table: "AppMessages", bundle: .cherry)
        case .discarded: String(localized: "Discarded", table: "AppMessages", bundle: .cherry)
        }
    }
}

extension FeatureRole {
    /// The helper's name as shown. `rawValue` stays English for prompts and thread titles.
    var displayName: String {
        switch self {
        case .interviewer: String(localized: "interviewer", table: "AppMessages", bundle: .cherry)
        case .researcher: String(localized: "researcher", table: "AppMessages", bundle: .cherry)
        case .planner: String(localized: "planner", table: "AppMessages", bundle: .cherry)
        case .refuter: String(localized: "refuter", table: "AppMessages", bundle: .cherry)
        }
    }
}
