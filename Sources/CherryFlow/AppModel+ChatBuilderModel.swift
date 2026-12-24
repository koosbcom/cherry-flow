import CherryCore
import Foundation

extension AppModel {
    func addChatBuilderModels(to material: inout ChatMaterial, dispatcher: String) async {
        guard onCherry, let cards = files.value?.cards else { return }
        let board = store, helper = helper
        let eligible = material.cards.indices.filter { i in
            guard let state = cards[material.cards[i].id] else { return false }
            return state.builder != nil && !state.scopedReview && [.building, .asking, .waiting, .ci, .verifying].contains(state.phase)
        }
        guard !eligible.isEmpty else { return }
        if modelIDs == nil { await readModelIDs() }
        material.modelChoices = chatModelChoices(known: modelIDs)
        for index in eligible {
            guard let thread = cards[material.cards[index].id]?.builder else { continue }
            if threadEngine(thread) == .t3, material.modelChoices.isEmpty { continue }
            material.cards[index].builderModel = await routedChatBuilderModel(thread, dispatcher: dispatcher, board: board, helper: helper)
        }
    }

    func readChatBuilderModel(card: String, dispatcher: String) async -> ChatBuilderModel? {
        guard let state = try? readDispatcherState(dispatcher),
              let thread = state.cards[card]?.builder else { return nil }
        return await routedChatBuilderModel(thread, dispatcher: dispatcher, board: store, helper: helper)
    }

    private func routedChatBuilderModel(_ thread: String, dispatcher: String, board: CardStore, helper: HelperSetup?) async -> ChatBuilderModel? {
        let commands = AppThreadCommands(thread: thread, store: board, helper: helper, dispatcher: dispatcher)
        do {
            guard case .model(let model?) = try await threadAction(
                .model, thread: thread, native: commands.native, runner: commands.runner, t3: commands.t3
            ) else { return nil }
            return ChatBuilderModel(thread: thread, selection: "\(model.provider)/\(model.model)")
        } catch {
            if threadEngine(thread) == .native, store == board { say(String(describing: error)) }
            return nil
        }
    }

    func applyChatBuilderModel(
        card: String, before: ChatBuilderModel, model: String, proposal: String, board: CardStore, epoch: Int
    ) async {
        let result: ChatModelChangeResult
        if case .cherry(let socket) = board {
            result = await requestChatModelChange(
                card: card, before: before, model: model, approvedBy: NSFullUserName(),
                socket: socket, dispatcher: URL(fileURLWithPath: folder)
            )
        } else {
            result = .unavailable
        }
        guard epoch == chatEpoch else { return }
        let message = chatModelChangeMessage(result)
        chat.finished(proposal, ok: result == .changed || result == .auditPending, message: message)
        if result == .auditPending { say(message) }
        hurryTrello()
    }

    private func chatModelChangeMessage(_ result: ChatModelChangeResult) -> String {
        switch result {
        case .changed: ""
        case .stale: String(localized: "The builder model changed since the card was read.", table: "Shell", bundle: .cherry)
        case .busy: String(localized: "The builder has work in progress. Try again when it stops.", table: "Shell", bundle: .cherry)
        case .unavailable: String(localized: "This card has no builder model available to change.", table: "Shell", bundle: .cherry)
        case .noReviewer: String(localized: "This model would leave the card without an independent reviewer.", table: "Shell", bundle: .cherry)
        case .auditPending: String(localized: "The builder model changed. The dispatcher will retry the history comment.", table: "Shell", bundle: .cherry)
        case .dispatcherUnavailable: String(localized: "The dispatcher does not support changing builder models yet.", table: "Shell", bundle: .cherry)
        case .failed, .requestFailed: String(localized: "The dispatcher could not change the builder model.", table: "Shell", bundle: .cherry)
        case .unconfirmed: String(localized: "The dispatcher did not confirm the model change. Check the card before trying again.", table: "Shell", bundle: .cherry)
        }
    }
}
