import CherryCore
import Foundation

extension AppModel {
    func startReadyTask(_ task: TaskItem) {
        guard onCherry, task.list == .ready else { return }
        if sample {
            say(String(localized: "Sample board: nothing was changed", table: "AppMessages", bundle: .cherry))
            return
        }
        Task { _ = await requestReadyTaskStart(card: task.id, activity: task.cardActivity) }
    }

    func requestReadyTaskStart(card: String, activity: Date?) async -> ReadyTaskStartResult {
        guard let activity else {
            say(startTaskMessage(.notReady))
            return .notReady
        }
        guard case .cherry(let socket) = store else {
            say(startTaskMessage(.unsupportedStore))
            return .unsupportedStore
        }
        guard !busyCards.contains(card) else { return .busy }
        let origin = folder
        let board = store
        setCardBusy(card, true)
        defer { setCardBusy(card, false) }
        say(String(localized: "Asking the dispatcher to start the task…", table: "AppMessages", bundle: .cherry))
        let result = await ReadyTaskStart.send(card: card, activity: activity, socket: socket, dispatcher: URL(fileURLWithPath: origin, isDirectory: true))
        if origin == folder && board == store {
            say(startTaskMessage(result))
            hurryTrello()
        }
        return result
    }

    func startTaskMessage(_ result: ReadyTaskStartResult) -> String {
        switch result {
        case .started: String(localized: "Task started", table: "AppMessages", bundle: .cherry)
        case .notReady: String(localized: "The task changed or is no longer in Ready. Check the board.", table: "AppMessages", bundle: .cherry)
        case .alreadyTracked: String(localized: "The dispatcher is already tracking this task.", table: "AppMessages", bundle: .cherry)
        case .projectUnavailable: String(localized: "The dispatcher cannot start this task with the current project settings.", table: "AppMessages", bundle: .cherry)
        case .projectFull: String(localized: "The project has reached its limit for running tasks.", table: "AppMessages", bundle: .cherry)
        case .policyBlocked: String(localized: "The project's rules currently block this task from starting.", table: "AppMessages", bundle: .cherry)
        case .startFailed: String(localized: "The dispatcher could not confirm the start. Check the task for details.", table: "AppMessages", bundle: .cherry)
        case .unsupportedStore: String(localized: "Starting a task here requires a Cherry Flow board. Select the Cherry Flow dispatcher in Settings.", table: "AppMessages", bundle: .cherry)
        case .dispatcherUnavailable: String(localized: "The dispatcher’s start request folder is missing. Check the dispatcher path in Settings and install or restart the dispatcher with Ready task start support.", table: "AppMessages", bundle: .cherry)
        case .requestFailed: String(localized: "Could not write the start request. Check write permissions on the dispatcher’s start request folder.", table: "AppMessages", bundle: .cherry)
        case .unconfirmed: String(localized: "The dispatcher did not confirm the start in time. Check the board.", table: "AppMessages", bundle: .cherry)
        case .busy: String(localized: "A change to this task is already in progress.", table: "AppMessages", bundle: .cherry)
        }
    }
}
