import Foundation

/// What opening the Chat from a decision touches in the app (CF-643). `askChat` is here so a test can see it is never called.
@MainActor public protocol ChatPrefilling: AnyObject {
    var chatOpen: Bool { get set }
    var chatDraft: String { get set }
    /// The one project this conversation has read, nil before its first question.
    var chatProject: String? { get }
    func askChat(_ question: String) async
    /// Starts over on `project`: a chat reads one project at a time.
    func newChat(changingTo project: String?)
}

/// The Operator's `Split:` button: opens `project`'s Chat with the proposal in the composer. A conversation on another
/// project is started over first, so the proposal never lands in that one. It sends nothing and leaves the card alone;
/// only the Chat's Apply makes or splits cards. True when it started a new chat.
@MainActor @discardableResult public func prefillChat(_ app: some ChatPrefilling, project: String, draft: String) -> Bool {
    var switched = false
    if !project.isEmpty, let asked = app.chatProject, !sameName(asked, project) {
        app.newChat(changingTo: project)
        switched = true
    }
    app.chatDraft = draft
    app.chatOpen = true
    return switched
}
