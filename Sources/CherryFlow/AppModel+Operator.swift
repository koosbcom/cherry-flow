import CherryCore
import Foundation

// CF-644: the Operator screen. runs.jsonl is read straight from disk on the Mac, on the board's own tick; no CherryAgent
// route serves it, so a paired iPad cannot reach it. 'Change this' posts `override: <text>` through `sendOverride`.

extension AppModel {
    /// The open board: the canonical id and the lists installed together by the last board read (`receiveBoard`), only
    /// while those lists come from the store and dispatcher folder a comment would go to (CF-644 F1).
    var operatorBoard: OperatorBoard? {
        operatorOpenBoard(canonicalID: trelloBoardCanonical, lists: trello.value,
                          readFromActiveStore: trelloStore == store && readFolder == folder && snapshotIsCurrent)
    }

    /// What the Operator screen shows now. 'Change this' is off while the dispatcher's files can't be read, and for a run
    /// whose recorded board is not the open board, or whose card is not on it (CF-644 F1).
    var operatorModel: OperatorScreenModel {
        operatorScreen(runs: operatorRuns, dispatcher: files.problem == nil ? files.value : nil, board: operatorBoard, now: now)
    }

    /// Reads runs.jsonl when its size or date changed. Only a file confirmed missing means no runs; any other failure
    /// keeps the last runs read and says why (CF-644 F2).
    func readOperatorRuns() {
        guard !sample else { return }
        switch readOperatorRunsFile(operatorRunsURL(home: FileManager.default.homeDirectoryForCurrentUser), after: operatorRunsStamp) {
        case .unchanged:
            return
        case .missing:
            if !operatorRuns.isEmpty { operatorRuns = [] }
            operatorRunsProblem = nil
            operatorRunsStamp = nil
        case .read(let data, let stamp):
            let runs = parseOperatorRuns(data)
            if runs != operatorRuns { operatorRuns = runs }
            operatorRunsProblem = nil
            operatorRunsStamp = stamp
        case .unreadable(let why):
            operatorRunsProblem = why
            operatorRunsStamp = nil
        }
    }

    /// Posts the run's correction to its card's builder. The row is built again from what is open now, so a board
    /// switch since the screen was drawn can't send it to another card. One at a time per run; the text stays until the
    /// store has the comment.
    func changeThis(_ shown: OperatorScreenRow) {
        guard !operatorSending.contains(shown.id),
              let row = operatorModel.rows.first(where: { $0.id == shown.id }), row.target == shown.target,
              case .success(let comment) = operatorChange(row, text: operatorDrafts[row.id] ?? "") else { return }
        operatorSending.insert(row.id)
        Task {
            // Checked again right before the POST: a board switch while access was on its way posts nothing.
            let sent = await sendOverride(row.target, comment, title: row.card) { [weak self] in
                guard let self else { return false }
                return operatorChangeStillOn(row, in: operatorModel)
            }
            operatorSending.remove(row.id)
            if sent { operatorDrafts[row.id] = nil }
        }
    }

    /// CF-646: on each tick, the daily 18:00 summary when it is due, at most once per mark. A project must have the
    /// Operator rule on and there must have been runs. The mark is saved before the notification is asked for; a save
    /// that fails shows nothing and the next tick tries again. While runs.jsonl cannot be read, it waits.
    func sendOperatorDigest() {
        guard !sample, operatorRunsProblem == nil, let notifier else { return } // stale runs would undercount
        let ruleOn = ProjectRulesBook.load(url: projectRulesFile).rules.values.contains { $0.operator }
        let url = operatorDigestStateURL(home: FileManager.default.homeDirectoryForCurrentUser)
        guard let send = try? operatorDigestTick(runs: operatorRuns, ruleOn: ruleOn, stateURL: url, now: now,
                                                 calendar: .current) else { return }
        notifier.showOperatorDigest(id: send.id, title: send.digest.title, body: send.digest.body)
    }
}
