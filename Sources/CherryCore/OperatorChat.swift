import Foundation

/// What opening the Chat from a decision touches in the app (CF-643). `askChat` is here so a test can see it is never called.
@MainActor public protocol ChatPrefilling: AnyObject {
    var chatOpen: Bool { get set }
    var chatDraft: String { get set }
    func askChat(_ question: String) async
}

/// The Operator's `Split:` button: opens the Chat with the proposal in the composer. It sends nothing and leaves the card alone;
/// only the Chat's Apply makes or splits cards.
@MainActor public func prefillChat(_ app: some ChatPrefilling, draft: String) {
    app.chatDraft = draft
    app.chatOpen = true
}
