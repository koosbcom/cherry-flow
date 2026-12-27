import CherryCore
import Foundation

// CF-470: the refactor rule's cards. On every board refresh, only on Cherry Flow's own store (CherryAgent makes the cards)
// and never on the sample board, each due job's files are read from its merged PRs with gh. Then `startedAt` goes to the
// ledger first, so a crash never makes a second card, the card is created in To Do, where the dispatcher takes it, and its
// id is written. A delivery whose PRs list no files gets no card: its entry is marked skipped "no files" and never retried.

/// One job and the PR numbers its files come from.
private struct RefactorWork: Sendable {
    var job: RefactorJob
    var prs: [Int]
}

extension AppModel {
    func runDueRefactors() {
        guard !sample, case .cherry = store, refactorWorker == nil, boardLists.value != nil, let data = files.value else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let rules = ProjectRulesBook.load(url: projectRulesURL(home: home))
        guard rules.rules.values.contains(where: \.refactor) else { return }
        let url = refactorLedgerURL(home: home)
        var ledger = RefactorLedger.load(url: url)
        let before = ledger
        var seen: Set<String> = []
        // Done build cards older than the board shows are only among the release candidates.
        let tasks = (snapshot.tasks + snapshot.releaseCandidates).filter { seen.insert($0.id).inserted }
        let jobs = dueRefactors(deliverables: book.deliverables, tasks: tasks, dispatcher: data, rules: rules, ledger: &ledger, now: Date())
        if ledger != before { try? ledger.save(url: url) }
        let byKey = Dictionary(book.deliverables.map { (refactorKey(project: $0.project, deliverable: $0.id), $0) }, uniquingKeysWith: { a, _ in a })
        let work = jobs.compactMap { job in
            byKey[job.key].map { RefactorWork(job: job, prs: refactorPRs(job: job, deliverable: $0, tasks: tasks, dispatcher: data)) }
        }
        guard !work.isEmpty else { return }
        let storeNow = store
        refactorWorker = Task { [weak self] in
            await self?.makeRefactorCards(work, store: storeNow, ledgerURL: url)
            self?.refactorWorker = nil
        }
    }

    /// One delivery at a time, each of its repos in turn.
    private func makeRefactorCards(_ work: [RefactorWork], store storeNow: CardStore, ledgerURL url: URL) async {
        let runner = AppModel.toolRunner
        var order: [String] = [], groups: [String: [RefactorWork]] = [:]
        for w in work {
            if groups[w.job.key] == nil { order.append(w.job.key) }
            groups[w.job.key, default: []].append(w)
        }
        for key in order {
            guard store == storeNow, let group = groups[key], let first = group.first?.job else { return }
            let found = await Task.detached {
                group.map { (job: $0.job, files: refactorFiles(repo: $0.job.repo, prs: $0.prs, runner: runner)) }
            }.value
            var ledger = RefactorLedger.load(url: url)
            var entry = ledger[project: first.project, deliverable: first.deliverable] ?? RefactorLedger.Entry()
            guard entry.startedAt == nil, entry.skipped == nil, store == storeNow else { continue }
            let withFiles = found.filter { !$0.files.isEmpty }
            entry.startedAt = Date()
            if withFiles.isEmpty { entry.skipped = "no files" }
            ledger[project: first.project, deliverable: first.deliverable] = entry
            // No card without `startedAt` on disk first.
            guard (try? ledger.save(url: url)) != nil else { return }

            var made: [String] = [], refused: [String] = [], unanswered = false
            for f in withFiles {
                let title = refactorCardTitle(project: f.job.project, feature: f.job.feature, repo: f.job.repo)
                let desc = refactorCardDesc(project: f.job.project, repo: f.job.repo, deliverable: f.job.deliverable, files: f.files)
                let r = await Web.load(CherryWriter().createTask(list: .toDo, title: title, desc: desc, agent: refactorAgentName))
                if r.status == 200, let id = (try? JSONSerialization.jsonObject(with: r.data) as? [String: Any])?["id"] as? String, !id.isEmpty {
                    made.append(id)
                } else if r.status == nil { unanswered = true } else { refused.append(agentError(r)) }
            }
            guard !withFiles.isEmpty else { continue }
            ledger = RefactorLedger.load(url: url)
            var after = ledger[project: first.project, deliverable: first.deliverable] ?? entry
            if !made.isEmpty { after.card = made.joined(separator: ", ") }
            // CherryAgent never answered, so nothing was made: a later refresh tries again (a card that did get made shows
            // on the board with its `Refactor of:` line, which stops the job too).
            else if unanswered { after.startedAt = nil }
            else { after.skipped = "refused: " + refused.joined(separator: "; ") }
            ledger[project: first.project, deliverable: first.deliverable] = after
            try? ledger.save(url: url)
            if !made.isEmpty { hurryBoard() }
        }
    }
}
