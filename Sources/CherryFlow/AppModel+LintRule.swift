import CherryCore
import Foundation

// CF-472: the lint rule's book and cards. When Rules… turns lint on, and on board refreshes after that, the repos of each
// project with lint on that `lint-repos.json` has not classified in the last 24 h are read with gh, one at a time, and the
// book is saved after each. Then every due job becomes a To Do card, only on Cherry Flow's own store (CherryAgent makes the
// cards) and never on the sample board, and the card's id goes to the book as `setupCard` right after it is created.

/// The one lint run in progress. AppModel lives on the main actor, so this does too.
@MainActor private var lintWorker: Task<Void, Never>?
/// When each repo was last tried, so a repo gh cannot read is not asked again on every refresh.
@MainActor private var lintTriedAt: [String: Date] = [:]
/// When each repo's card was last asked of CherryAgent, so a refused card is not asked again on every refresh.
@MainActor private var lintCardTriedAt: [String: Date] = [:]
/// How long a repo gh could not read, or a card CherryAgent refused, waits before it is tried again.
private let lintRetryAfter: TimeInterval = 3_600

extension AppModel {
    /// Called after a good save of `project`'s rules, with what the file held before and holds now (nil: no rules).
    func lintRuleChanged(project: String, old: ProjectRules?, new: ProjectRules?) {
        guard new?.lint == true, old?.lint != true else { return }
        runDueLintSetups()
    }

    /// Reads the repos due a read and makes the due cards. Does nothing while a run is going or no project has lint on.
    func runDueLintSetups() {
        guard !sample, case .cherry = store, lintWorker == nil, boardLists.value != nil else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let rules = ProjectRulesBook.load(url: projectRulesURL(home: home))
        let projects = rules.rules.filter { $0.value.lint }.keys.sorted()
        guard !projects.isEmpty else { return }
        let url = lintBookURL(home: home)
        let book = LintBook.load(url: url)
        let now = Date()
        var repos: [String: [String]] = [:], bases: [String: String] = [:]
        for project in projects {
            let added = step9ByProject.first { sameName($0.key, project) }?.value.added
            repos[project] = CherryCore.projectRepos(project: project, added: added, configRepos: configData.map { configRepoBusinesses(config: $0) } ?? [:],
                                          businessOf: projectBusiness())
            for (repo, r) in added?.repos ?? [:] { bases[repo.lowercased()] = r.baseBranch }
        }
        var toRead: [String] = []
        for repo in projects.flatMap({ reposToRead(repos: repos[$0] ?? [], book: book, now: now) })
        where !toRead.contains(where: { $0.lowercased() == repo.lowercased() }) {
            if let at = lintTriedAt[repo.lowercased()], now.timeIntervalSince(at) < lintRetryAfter { continue }
            toRead.append(repo)
        }
        let descs = lintBoardDescs()
        let anyDue = projects.contains { p in
            dueLintSetups(project: p, repos: repos[p] ?? [], book: book, boardDescs: descs, rules: rules[p]).contains { lintCardMayTry($0.repo, now: now) }
        }
        guard !toRead.isEmpty || anyDue else { return }
        let storeNow = store
        lintWorker = Task { [weak self] in
            await self?.runLint(read: toRead, bases: bases, projects: projects, repos: repos, store: storeNow, bookURL: url)
            lintWorker = nil
        }
    }

    /// False while the repo's last card request is less than `lintRetryAfter` old.
    private func lintCardMayTry(_ repo: String, now: Date) -> Bool {
        guard let at = lintCardTriedAt[repo.lowercased()] else { return true }
        return now.timeIntervalSince(at) >= lintRetryAfter
    }

    /// Every card desc on the board, for the `Lint setup:` lines.
    private func lintBoardDescs() -> [String] { (boardLists.value ?? []).flatMap { $0.cards.map(\.desc) } }

    private func runLint(read: [String], bases: [String: String], projects: [String], repos: [String: [String]],
                         store storeNow: CardStore, bookURL url: URL) async {
        let runner = AppModel.toolRunner
        for repo in read {
            guard store == storeNow else { return }
            lintTriedAt[repo.lowercased()] = Date()
            let base = bases[repo.lowercased()]
            let lint = await Task.detached { () -> RepoLint? in
                guard let b = releaseBase(repo: repo, base: base, runner: runner) else { return nil }
                return readRepoLint(repo: repo, base: b, runner: runner)
            }.value
            guard let lint else { continue }
            var book = LintBook.load(url: url)
            book[repo: repo] = LintBook.Entry(lint: lint, readAt: Date(), setupCard: book[repo: repo]?.setupCard)
            try? book.save(url: url)
        }

        var made = false
        for project in projects {
            // The rule may have been turned off while the repos were read.
            let rules = ProjectRulesBook.load(url: projectRulesURL(home: FileManager.default.homeDirectoryForCurrentUser))
            let jobs = dueLintSetups(project: project, repos: repos[project] ?? [], book: LintBook.load(url: url),
                                     boardDescs: lintBoardDescs(), rules: rules[project])
            for job in jobs where lintCardMayTry(job.repo, now: Date()) {
                guard store == storeNow, !sample else { return }
                lintCardTriedAt[job.repo.lowercased()] = Date()
                let r = await Web.load(CherryWriter().createTask(list: .toDo, title: lintSetupCardTitle(job: job),
                                                                 desc: lintSetupCardDesc(job: job), agent: lintSetupAgentName))
                guard r.status == 200, let id = (try? JSONSerialization.jsonObject(with: r.data) as? [String: Any])?["id"] as? String,
                      !id.isEmpty else { continue }
                var book = LintBook.load(url: url)
                if var e = book[repo: job.repo] {
                    e.setupCard = id
                    book[repo: job.repo] = e
                    try? book.save(url: url)
                }
                made = true
            }
        }
        if made { hurryBoard() }
    }
}
