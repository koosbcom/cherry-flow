import CherryCore
import Foundation
import Testing
@testable import CherryFlow

@Suite @MainActor struct ChatSessionNavigationTests {
    @Test("Browsing does not end the active chat")
    func browsingKeepsTheConversation() {
        let model = AppModel(sample: true)
        model.project = "Storefront"
        model.chatProjectAsked = "Storefront"
        let context = ChatScreenContext(screen: "Board", project: "Storefront")
        var conversation = ChatSession(
            id: "sample-chat",
            turns: [ChatTurn(question: "How does checkout work?", context: context, answer: "Open the cart.", pending: false)]
        )
        conversation.clonePaths = [SessionClone(repo: "acme/shop", path: URL(fileURLWithPath: "/example/shop"))]
        model.chat = conversation

        for selection: String? in [nil, "Inventory", "Storefront"] {
            model.project = selection
            #expect(model.chat == conversation)
            #expect(model.chatProjectAsked == "Storefront")
        }
    }
}
