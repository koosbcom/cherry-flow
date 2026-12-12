import CherryCore
import SwiftUI

/// Board, Decisions (with how many wait) and New idea, sharing one model. The board and the decisions are read together on
/// launch and each time the app comes to the front; answers still in their 5 seconds are taken back when it leaves.
struct HubScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: RemoteBoardModel
    @State private var tab: Tab = .board

    enum Tab: Hashable { case board, decisions, idea }

    init(connection: Connection) {
        _model = State(initialValue: RemoteBoardModel(agent: { [weak connection] in connection?.agent() }))
    }

    var body: some View {
        TabView(selection: $tab) {
            BoardScreen(model: model)
                .tabItem { Label("Board", systemImage: "rectangle.split.3x1") }
                .tag(Tab.board)
            DecisionsScreen(model: model)
                .tabItem { Label("Decisions", systemImage: "questionmark.bubble") }
                .badge(model.decisions.count)
                .tag(Tab.decisions)
            IdeaSheet(model: model)
                .tabItem { Label("New idea", systemImage: "lightbulb") }
                .tag(Tab.idea)
        }
        .tabViewStyle(.sidebarAdaptable)
        // On launch and each time the app comes to the front; nothing else reads while it is open.
        .task { await model.refresh() }
        // Disconnect or a new pairing ends this screen: answers still waiting would otherwise go to whichever Mac comes next.
        .onDisappear { model.leaving("This answer was not sent, because this iPad was disconnected.") }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refresh() } } else { model.leaving() }
        }
    }
}
