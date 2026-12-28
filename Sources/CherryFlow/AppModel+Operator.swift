import CherryCore
import Foundation

// CF-644: the Operator screen. runs.jsonl is read straight from disk on the Mac, on the board's own tick; no CherryAgent
// route serves it, so a paired iPad cannot reach it. 'Change this' posts `override: <text>` through `sendOverride`.

extension AppModel {
    /// The open board's cards by id and short link, with their project. Nil until the board that is open has been read,
    /// and nil while the app follows a dispatcher folder other than the one that writes runs.jsonl: its board is not
    /// the runs' board (CF-644 F1).
    var operatorBoard: OperatorBoard? {
        guard sample || (snapshotIsCurrent && operatorRunsBelong(toDispatcher: folder, home: FileManager.default.homeDirectoryForCurrentUser))
        else { return nil }
        var projects: [String: String] = [:]
        for t in snapshot.tasks {
            projects[t.id] = t.project
            if !t.shortLink.isEmpty { projects[t.shortLink] = t.project }
        }
        return OperatorBoard(projects: projects)
    }

    /// What the Operator screen shows now. 'Change this' is off while the dispatcher's files can't be read, and for a run
    /// whose card is not the open board's card of that number (CF-644 F1).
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
            let sent = await sendOverride(row.target, comment, title: row.card)
            operatorSending.remove(row.id)
            if sent { operatorDrafts[row.id] = nil }
        }
    }
}
