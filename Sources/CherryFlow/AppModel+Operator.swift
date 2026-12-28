import CherryCore
import Foundation

// CF-644: the Operator screen. runs.jsonl is read straight from disk on the Mac, on the board's own tick; no CherryAgent
// route serves it, so a paired iPad cannot reach it. 'Change this' posts `override: <text>` through `sendOverride`.

extension AppModel {
    /// What the Operator screen shows now. 'Change this' is off while the dispatcher's files can't be read.
    var operatorModel: OperatorScreenModel {
        operatorScreen(runs: operatorRuns, dispatcher: files.problem == nil ? files.value : nil, now: now)
    }

    /// Reads runs.jsonl when its size or date changed. A missing file is no runs yet; an unreadable one keeps the last
    /// runs read and says why.
    func readOperatorRuns() {
        guard !sample else { return }
        let url = operatorRunsURL(home: FileManager.default.homeDirectoryForCurrentUser)
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let attributes else {
            if FileManager.default.fileExists(atPath: url.path) {
                operatorRunsProblem = String(localized: "The runs file could not be read: \(url.path)", table: "Operator", bundle: .cherry)
                operatorRunsStamp = nil
            } else {
                if !operatorRuns.isEmpty { operatorRuns = [] }
                operatorRunsProblem = nil
                operatorRunsStamp = nil
            }
            return
        }
        let stamp = "\(attributes[.modificationDate] as? Date ?? .distantPast) \(attributes[.size] as? Int ?? 0)"
        if stamp == operatorRunsStamp { return }
        do {
            let runs = parseOperatorRuns(try Data(contentsOf: url))
            if runs != operatorRuns { operatorRuns = runs }
            operatorRunsProblem = nil
            operatorRunsStamp = stamp
        } catch {
            operatorRunsProblem = String(localized: "The runs file could not be read: \(error.localizedDescription)", table: "Operator", bundle: .cherry)
            operatorRunsStamp = nil
        }
    }

    /// Posts the row's correction to its card's builder. One at a time per run; the text stays until it is on the card.
    func changeThis(_ row: OperatorScreenRow) {
        guard !operatorSending.contains(row.id) else { return }
        guard case .success(let comment) = operatorChange(row, text: operatorDrafts[row.id] ?? "") else { return }
        operatorSending.insert(row.id)
        Task {
            let sent = await sendOverride(row.target, comment, title: row.card)
            operatorSending.remove(row.id)
            if sent { operatorDrafts[row.id] = nil }
        }
    }
}
