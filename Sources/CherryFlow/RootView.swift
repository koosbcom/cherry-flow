import CherryCore
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
            ZStack(alignment: .trailing) {
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                if let task = model.task(model.openTask) {
                    TaskDetail(task: task)
                        .padding(10)
                        .transition(still ? AnyTransition.opacity : AnyTransition.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .onAppear { model.openMain = { openWindow(id: "main") } }
        .foregroundStyle(.white)
        .background { Backdrop(screen: model.screen) }
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) { AnswersOnTheirWay().frame(maxWidth: 620); notice }.padding(.bottom, 22)
        }
        .animation(still ? nil : .cherrySpring, value: model.openTask)
        .animation(still ? nil : .cherrySpring, value: model.notice)
        .overlay { if model.featureOpen { FeatureFlowView().transition(still ? AnyTransition.opacity : AnyTransition.opacity.combined(with: .scale(scale: 0.98))) } }
        .animation(still ? nil : .cherrySpring, value: model.featureOpen)
        .toolbar { featureToolbar(can: model.canPlanFeatures, drafts: model.featureDrafts.active.count) }
        .toolbar(model.featureOpen ? .hidden : .visible, for: .windowToolbar) // the flow covers the window and has its own buttons
    }

    /// New Feature… on the trailing edge of every screen, with the drafts beside it when there are some (UI2 §1).
    /// Its values are read in `body`, so the toolbar follows them. No background of our own: the toolbar is glass already.
    @ToolbarContentBuilder private func featureToolbar(can: Bool, drafts: Int) -> some ToolbarContent {
        // On macOS `.primaryAction` sits at the leading edge; a flexible spacer first pushes these to the trailing edge.
        if can {
            ToolbarSpacer(.flexible)
            if drafts > 0 {
                ToolbarItem { FeatureDraftsMenu() }
                ToolbarSpacer(.fixed)
            }
            ToolbarItem { NewFeatureButton() }
        }
    }

    @ViewBuilder private var content: some View {
        if !model.loaded {
            Waiting()
        } else {
            switch model.screen {
            case .overview: OverviewView()
            case .decisions: DecisionsView()
            case .board: BoardView()
            case .deliverables: DeliverablesView()
            case .backlog: TaskListView(kind: .backlog, hint: "Ideas and work that waits on someone else. Nothing here starts by itself.")
            case .discarded: TaskListView(kind: .discarded, hint: "Dropped tasks. You can still open them.")
            }
        }
    }

    @ViewBuilder private var notice: some View {
        if let text = model.notice {
            Text(text).padding(.horizontal, 22).padding(.vertical, 13)
                .glassEffect(.regular, in: .capsule)
                .transition(still ? AnyTransition.opacity : AnyTransition.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Before the first read, and when it cannot happen.
private struct Waiting: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(spacing: 14) {
            if model.problems.isEmpty {
                ProgressView()
                Text("Reading your board")
            } else {
                Text("The board could not be read").font(.system(size: 28, weight: .semibold))
                ForEach(model.problems, id: \.self) { Text($0).foregroundStyle(Color.soft) }
                SettingsLink { Text("Open Settings").padding(.horizontal, 8) }.buttonStyle(.glass).controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @Namespace private var pills

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(spacing: 2) { ForEach(Screen.allCases) { screenRow($0) } }
            VStack(alignment: .leading, spacing: 2) {
                Text("Projects").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.soft).padding(.leading, 10).padding(.bottom, 4)
                projectRow("All projects", nil)
                ForEach(model.snapshot.projects, id: \.self) { projectRow($0, $0) }
            }
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.problems, id: \.self) { Text($0).font(.system(size: 12)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
                Text("Answers are posted on Trello as you").font(.system(size: 12)).foregroundStyle(Color.soft)
            }
            .padding(.horizontal, 10)
        }
        .padding(.horizontal, 10).padding(.top, 46).padding(.bottom, 14)
        .frame(width: 216)
        .frame(maxHeight: .infinity)
        .pane(18)
        .padding(10)
        .ignoresSafeArea(edges: .top)
        .animation(still ? nil : .cherrySpring, value: model.screen)
        .animation(still ? nil : .cherrySpring, value: model.project)
    }

    private func count(_ s: Screen) -> Int? {
        switch s {
        case .overview: nil
        case .decisions: model.decisions.count
        case .board: model.snapshot.columns(project: model.project).map(\.tasks.count).reduce(0, +)
        case .deliverables: model.deliverables.count
        case .backlog: model.snapshot.tasks(in: .backlog, project: model.project).count
        case .discarded: model.snapshot.tasks(in: .discarded, project: model.project).count
        }
    }

    private func screenRow(_ s: Screen) -> some View {
        let n = count(s), alert = (s == .decisions && (n ?? 0) > 0) || (s == .deliverables && !model.readyDeliverables.isEmpty)
        return Button { model.screen = s; model.openTask = nil } label: {
            HStack {
                Text(s.rawValue).fontWeight(.medium)
                Spacer()
                if let n {
                    Text("\(n)").font(.system(size: 12)).monospacedDigit().foregroundStyle(alert ? Color.white : Color.soft)
                        .padding(.horizontal, 8).padding(.vertical, 1)
                        .background(alert ? Color.cherry : Color.clear, in: .capsule)
                }
            }
            .padding(.horizontal, 10).frame(height: 36)
        }
        .buttonStyle(SoftButton(radius: 10))
        .background { if model.screen == s { pill.matchedGeometryEffect(id: "screen", in: pills) } }
        .accessibilityAddTraits(model.screen == s ? .isSelected : [])
    }

    private func projectRow(_ name: String, _ value: String?) -> some View {
        Button { model.project = value; model.topic = nil; model.openTask = nil } label: {
            HStack {
                Text(name).lineLimit(1)
                Spacer()
                let n = model.snapshot.running(project: value).count
                if value != nil, n > 0 { Text("\(n) running").font(.system(size: 12)).foregroundStyle(Color.soft) }
            }
            .padding(.horizontal, 10).frame(height: 34)
        }
        .buttonStyle(SoftButton(radius: 10))
        .background { if model.project == value { pill.matchedGeometryEffect(id: "project", in: pills) } }
        .accessibilityAddTraits(model.project == value ? .isSelected : [])
    }

    private var pill: some View { RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.17)) }
}
