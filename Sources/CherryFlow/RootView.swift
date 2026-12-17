import CherryCore
import SwiftUI

extension Screen {
    /// The screen's name in the sidebar and the Go menu. `rawValue` stays the English id.
    var title: String {
        switch self {
        case .overview: String(localized: "Overview", table: "Shell", bundle: .cherry)
        case .decisions: String(localized: "Decisions", table: "Shell", bundle: .cherry)
        case .board: String(localized: "Board", table: "Shell", bundle: .cherry)
        case .deliverables: String(localized: "Deliverables", table: "Shell", bundle: .cherry)
        case .backlog: String(localized: "Backlog", table: "Shell", bundle: .cherry)
        case .discarded: String(localized: "Discarded", table: "Shell", bundle: .cherry)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var still
    /// The width beside the sidebar, where the screens and the card panel go.
    @State private var zone: CGFloat = 0

    var body: some View {
        let open = model.featureOpen || model.addingProject // New Feature and Add project… cover the window the same way
        HStack(spacing: 0) {
            Sidebar()
            ZStack(alignment: .trailing) {
                screenArea
                if let task = model.task(model.openTask) {
                    TaskDetail(task: task)
                        .padding(CGFloat(CardPanelLayout.inset))
                        .transition(still ? AnyTransition.opacity : AnyTransition.move(edge: .trailing).combined(with: .opacity))
                }
                if model.chatOpen {
                    ChatPanel()
                        .padding(10)
                        .transition(still ? AnyTransition.opacity : AnyTransition.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { zone = $0 }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) { StaleBuildBanner().frame(maxWidth: 620); AnswersOnTheirWay().frame(maxWidth: 620); notice }.padding(.bottom, 22)
        }
        // While the flow is open the app behind it recedes and is out of reach: no clicks, no focus, nothing read aloud.
        .scaleEffect(open && !still ? 0.97 : 1)
        .opacity(open ? 0 : 1)
        .accessibilityHidden(open)
        .disabled(open)
        .allowsHitTesting(!open)
        .onAppear { model.openMain = { openWindow(id: "main") } }
        .foregroundStyle(.white)
        .overlay {
            if model.addingProject {
                AddProjectView()
                    .accessibilityAddTraits(.isModal)
                    .transition(still ? AnyTransition.opacity : AnyTransition.scale(scale: 0.97, anchor: .topLeading).combined(with: .opacity))
            } else if open {
                FeatureFlowView()
                    .accessibilityAddTraits(.isModal)
                    .transition(still ? AnyTransition.opacity : AnyTransition.scale(scale: 0.97, anchor: model.featureFromHero ? UnitPoint(x: 0.3, y: 0.4) : .topTrailing).combined(with: .opacity))
            }
        }
        // CF-376: the flows hide the sidebar, so the agent warning and its Settings button show over them too.
        .overlay(alignment: .bottomLeading) {
            if open, model.agentMismatch17 != nil {
                AgentMismatchBanner().padding(14).frame(maxWidth: 340, alignment: .leading)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14)).padding(18)
            }
        }
        // One backdrop for the whole window; the flow has its own places for the spheres.
        .background { Backdrop(place: open ? .feature(review: model.addingProject ? (model.projectDraft?.locked ?? false) : (model.shownFeature?.locked ?? false)) : .screen(model.screen)) }
        .animation(still ? nil : .cherrySpring, value: model.openTask)
        .animation(still ? nil : .cherrySpring, value: model.chatOpen)
        .animation(still ? nil : .cherrySpring, value: model.notice)
        .animation(Motion.a(Motion.morph, still), value: open)
        .toolbar { featureToolbar(can: model.canPlanFeatures, drafts: model.featureDrafts.active.count) }
        .sheet(item: Binding(get: { model.groupEdit }, set: { model.groupEdit = $0 })) { GroupEditSheet(edit: $0).environment(model).preferredColorScheme(.dark) }
        .sheet(item: Binding(get: { model.repoOffer }, set: { model.repoOffer = $0 })) { RepoOfferSheet(offer: $0).environment(model).preferredColorScheme(.dark) }
        .sheet(isPresented: Binding(get: { model.credentials16.screen != nil }, set: { if !$0 { model.closeCredentials() } })) { CredentialsView().environment(model).preferredColorScheme(.dark) }
        .toolbar(open ? .hidden : .visible, for: .windowToolbar) // the flow covers the window and has its own buttons
    }

    /// New Feature… on the trailing edge of every screen: one control, with the drafts in its menu when there are some (UI3 C7).
    /// Untinted: the red belongs to what needs him on the screen. No background of our own: the toolbar is glass already.
    /// Add project… beside it: a symbol in its own glass group (a fixed spacer keeps it apart from the text-labelled New Feature…),
    /// shown even when no feature can be planned yet, since adding the first project is how that starts. Both untinted (HIG:
    /// one prominent action at most, and creating isn't it). The menu bar has both commands with their shortcuts.
    @ToolbarContentBuilder private func featureToolbar(can: Bool, drafts: Int) -> some ToolbarContent {
        // On macOS `.primaryAction` sits at the leading edge; a flexible spacer first pushes the items to the trailing edge.
        ToolbarSpacer(.flexible)
        ToolbarItem { AddProjectButton() }
        if can {
            ToolbarSpacer(.fixed)
            ToolbarItem { NewFeatureButton() }
        }
        ToolbarSpacer(.fixed)
        ToolbarItem { ChatToolbarButton() }
    }

    /// CF-313: in a narrow window the open card panel stands beside the screen instead of over it, and a screen
    /// with less room than it needs keeps its width and scrolls sideways, so nothing hides behind the panel or the
    /// window's edge. Wide windows lay out exactly as before: the content is exactly as wide as the scroll view, so it
    /// cannot move. No `scrollDisabled` here: it would reach the screens' own scroll views. The scroll view is always
    /// there, so opening the panel never rebuilds the screen.
    private var screenArea: some View {
        let panelOpen = model.task(model.openTask) != nil
        let docked = CardPanelLayout.docks(contentWidth: Double(zone), panelOpen: panelOpen)
        let room = CGFloat(CardPanelLayout.room(contentWidth: Double(zone), panelOpen: panelOpen))
        let width = zone > 0 ? CGFloat(CardPanelLayout.layoutWidth(room: Double(room), board: model.screen == .board)) : nil
        let fits = width.map { $0 <= room + 0.5 } ?? true
        return ScrollView(.horizontal) {
            content
                .frame(width: fits ? (zone > 0 ? room : nil) : width)
                .frame(maxHeight: .infinity, alignment: .topLeading)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .scrollClipDisabled(fits)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.trailing, docked ? CGFloat(CardPanelLayout.reserved) : 0)
    }

    @ViewBuilder private var content: some View {
        if model.agentNotRunning && !model.sample {
            AgentNotRunning() // CF-382: no board without the agent, and no fall back to Trello
        } else if !model.loaded {
            Waiting()
        } else {
            switch model.screen {
            case .overview: OverviewView()
            case .decisions: DecisionsView()
            case .board: BoardView()
            case .deliverables: DeliverablesView()
            case .backlog: TaskListView(kind: .backlog, hint: String(localized: "Ideas and work that waits on someone else. Nothing here starts by itself.", table: "Shell", bundle: .cherry))
            case .discarded: TaskListView(kind: .discarded, hint: String(localized: "Dropped tasks. You can still open them.", table: "Shell", bundle: .cherry))
            }
        }
    }

    @ViewBuilder private var notice: some View {
        if let text = model.notice {
            Text(text).padding(.horizontal, 22).padding(.vertical, 13)
                .surfaceCapsule()
                .transition(still ? AnyTransition.opacity : AnyTransition.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// CF-382: nothing answers on the agent's socket, so there is no board to show. The app never falls back to Trello.
private struct AgentNotRunning: View {
    @Environment(\.openSettings) private var openSettings
    @AppStorage(SettingsKeys.tab) private var tab: SettingsTab = .general

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "server.rack").font(.system(size: 34)).foregroundStyle(Color.amber)
            Text("Agent not running", tableName: "Agent", bundle: .cherry).font(.system(size: 28, weight: .semibold))
            Text(agentNotRunningText).foregroundStyle(Color.soft).multilineTextAlignment(.center).frame(maxWidth: 460)
            Button { tab = .agent; openSettings() } label: { Text("Open Settings ▸ Agent", tableName: "Agent", bundle: .cherry).padding(.horizontal, 8) }
                .buttonStyle(.glass).controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Before the first read, and when it cannot happen.
private struct Waiting: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(spacing: 14) {
            if model.problems.isEmpty {
                ProgressView()
                Text("Reading your board", tableName: "Shell", bundle: .cherry)
            } else {
                Text("The board could not be read", tableName: "Shell", bundle: .cherry).font(.system(size: 28, weight: .semibold))
                ForEach(model.problems, id: \.self) { Text($0).foregroundStyle(Color.soft) }
                SettingsLink { Text("Open Settings", tableName: "Shell", bundle: .cherry).padding(.horizontal, 8) }.buttonStyle(.glass).controlSize(.large)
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
                projectsHeader
                projectRow(String(localized: "All projects", table: "Shell", bundle: .cherry), nil)
                ForEach(model.sidebarProjects, id: \.self) { projectRow($0, $0) }
            }
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 8) {
                AgentMismatchBanner() // CF-376
                ForEach(model.problems, id: \.self) { Text($0).font(.system(size: 12)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
                Text("Answers are posted on the cards as you", tableName: "Shell", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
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
        case .deliverables: model.deliverables.filter { !$0.shipped }.count
        case .backlog: model.snapshot.tasks(in: .backlog, project: model.project).count
        case .discarded: model.snapshot.tasks(in: .discarded, project: model.project).count
        }
    }

    private func screenRow(_ s: Screen) -> some View {
        let n = count(s), alert = (s == .decisions && (n ?? 0) > 0) || (s == .deliverables && !model.readyDeliverables.isEmpty)
        return Button { model.screen = s; model.openTask = nil } label: {
            HStack {
                Text(s.title).fontWeight(.medium)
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
                if value != nil, n > 0 { Text("\(n) running", tableName: "Shell", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft) }
            }
            .padding(.horizontal, 10).frame(height: 34)
        }
        .buttonStyle(SoftButton(radius: 10))
        .background { if model.project == value { pill.matchedGeometryEffect(id: "project", in: pills) } }
        .accessibilityAddTraits(model.project == value ? .isSelected : [])
        .contextMenu { if let value { GroupEditMenu(project: value) } }
    }

    /// "Projects" with a "+" at its end: the macOS way to add to a sidebar list. Always visible rather than on hover
    /// (`.sectionActions` shows it only on hover and needs a List; this sidebar is a custom pane).
    private var projectsHeader: some View {
        HStack(spacing: 0) {
            Text("Projects", tableName: "Shell", bundle: .cherry).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.soft)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Button { openAddProject(model) } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.soft)
                    .frame(width: 24, height: 24).contentShape(.rect)
            }
            .buttonStyle(SoftButton(radius: 7))
            .accessibilityLabel(Text("Add project", tableName: "Shell", bundle: .cherry))
            .help(String(localized: "Add a project from its folders (⇧⌘N)", table: "Shell", bundle: .cherry))
        }
        .padding(.leading, 10).padding(.trailing, 4).padding(.bottom, 2)
    }

    private var pill: some View { RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.17)) }
}

/// Step 8: "Create private repo <owner>/<project>-vault?", once per project.
private struct RepoOfferSheet: View {
    let offer: RepoOffer
    @Environment(AppModel.self) private var model
    @State private var owner = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keep the \(offer.project) vault on GitHub?", tableName: "Shell", bundle: .cherry).font(.system(size: 17, weight: .semibold))
            Text("Cherry Flow creates a private repo and pushes the vault every 5 minutes. It never pushes to a repo that is not private.", tableName: "Shell", bundle: .cherry).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                TextField(String(localized: "Owner", table: "Shell", bundle: .cherry), text: $owner).textFieldStyle(.roundedBorder).frame(width: 160)
                Text(verbatim: "/ \(vaultRepoName(project: offer.project))").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(String(localized: "Not now", table: "Shell", bundle: .cherry)) { model.answerRepoOffer(create: false, owner: owner) }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Create private repo", table: "Shell", bundle: .cherry)) { model.answerRepoOffer(create: true, owner: owner) }.keyboardShortcut(.defaultAction).disabled(owner.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24).frame(width: 440)
        .dismissOnOutsideClick(
            id: "repo-offer-sheet",
            kind: .sheet,
            zOrder: PanelLayer.sheet
        ) {
            model.answerRepoOffer(create: false, owner: owner)
        }
        .onAppear { owner = offer.owner }
    }
}

/// Step 13: newer code is merged than this copy of the app was built from.
private struct StaleBuildBanner: View {
    @Environment(AppModel.self) private var model
    @State private var copied = false
    private let command = "bash scripts/build-app.sh --open"

    var body: some View {
        if model.staleBannerShows {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Newer code is merged", tableName: "Shell", bundle: .cherry).fontWeight(.semibold)
                    Text("Quit Cherry Flow, then run this in the cherry-flow folder: \(command)", tableName: "Shell", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled)
                }
                Spacer(minLength: 8)
                Button { model.copy(command); copied = true } label: { copied ? Text("Copied", tableName: "Shell", bundle: .cherry) : Text("Copy", tableName: "Shell", bundle: .cherry) }.buttonStyle(.glass)
                Button { model.dismissStaleBanner() } label: { Image(systemName: "xmark").fontWeight(.semibold) }
                    .buttonStyle(.glass)
                    .help(Text("Hide until main has a newer commit", tableName: "Shell", bundle: .cherry))
                    .accessibilityLabel(Text("Close this notice", tableName: "Shell", bundle: .cherry))
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .surfaceCapsule()
        }
    }
}
