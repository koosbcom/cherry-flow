import Foundation

public struct ChatBuilderModel: Codable, Equatable, Sendable {
    public let thread: String
    public let selection: String

    public init(thread: String, selection: String) {
        self.thread = thread
        self.selection = selection
    }

    /// The selection reported by the same t3ctl command the dispatcher uses for its builder.
    public init?(thread: String, output: String) {
        struct Selection: Decodable { let instanceId: String; let model: String }
        guard let line = output.split(whereSeparator: \.isNewline).last,
              let json = line.firstIndex(of: "{"),
              let pick = try? JSONDecoder().decode(Selection.self, from: Data(line[json...].utf8)),
              !pick.instanceId.isEmpty, !pick.model.isEmpty else { return nil }
        self.init(thread: thread, selection: "\(pick.instanceId)/\(pick.model)")
    }
}

/// Uses the same provider list and model suggestions as Settings, with aliases resolved for T3.
public func chatModelChoices(known: [String: [String]]?) -> Set<String> {
    guard let known else { return [] }
    return Set(settingsModelProviders.flatMap { provider in
        let available = Set(known[provider] ?? [])
        return settingsModelSuggestions(provider, known: known).compactMap { model -> String? in
            let id = resolveModelID(ModelPick(provider: provider, model: model))
            guard model != "default", available.contains(model) || available.contains(id) else { return nil }
            return "\(provider)/\(id)"
        }
    })
}

public enum ChatModelChangeResult: String, Decodable, Sendable {
    case changed, stale, busy, unavailable, noReviewer, failed, auditPending
    case dispatcherUnavailable, requestFailed, unconfirmed
}

public func requestChatModelChange(
    card: String, before: ChatBuilderModel, model: String, approvedBy: String, socket: String, dispatcher: URL
) async -> ChatModelChangeResult {
    struct Request: Encodable {
        let card: String
        let before: ChatBuilderModel
        let model: String
        let approvedBy: String
        let socket: String
        let expiresAt: Int64
    }
    return await dispatcherRequest(
        in: dispatcher.appendingPathComponent("model-change-requests", isDirectory: true),
        unavailable: .dispatcherUnavailable, writeFailed: .requestFailed, unconfirmed: .unconfirmed
    ) { Request(card: card, before: before, model: model, approvedBy: approvedBy, socket: socket, expiresAt: $0) }
}
