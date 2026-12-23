import CherryCore
import SwiftUI

/// The Rules… sheet draws the switches and free text saved by CherryCore's `ProjectRulesScreen`.
struct ProjectRulesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool

    private var screen: ProjectRulesScreen? { model.projectRulesScreen }
    private var project: String { screen?.project ?? "" }

    private var release: Binding<Bool> {
        Binding(get: { model.projectRulesScreen?.release ?? false }, set: { model.projectRulesScreen?.release = $0 })
    }
    private var autoMerge: Binding<Bool> {
        Binding(get: { model.projectRulesScreen?.autoMerge ?? false }, set: { model.projectRulesScreen?.autoMerge = $0 })
    }
    private var autoMergeFeature: Binding<Bool> {
        Binding(get: { model.projectRulesScreen?.autoMergeFeature ?? false }, set: { model.projectRulesScreen?.autoMergeFeature = $0 })
    }
    private var refactor: Binding<Bool> {
        Binding(get: { model.projectRulesScreen?.refactor ?? false }, set: { model.projectRulesScreen?.refactor = $0 })
    }
    private var lint: Binding<Bool> {
        Binding(get: { model.projectRulesScreen?.lint ?? false }, set: { model.projectRulesScreen?.lint = $0 })
    }
    private var text: Binding<String> {
        Binding(get: { model.projectRulesScreen?.text ?? "" }, set: { model.projectRulesScreen?.text = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rules for \(project)", tableName: "ProjectRules", bundle: .cherry)
                .font(.system(size: 20, weight: .semibold)).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: release) {
                        Text("Publish a GitHub release on every merge into the base branch, also merges made outside the app.", tableName: "ProjectRules", bundle: .cherry)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(.switch)
                    // Amber: the release runs as the owner, which is worth a second look before turning it on.
                    Text("The release is made with your gh login, so it starts every workflow of the repo that runs on release.", tableName: "ProjectRules", bundle: .cherry)
                        .font(.callout).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: autoMerge) { Text("Auto-merge", tableName: "ProjectRules", bundle: .cherry) }
                        .toggleStyle(.switch)
                    Text("Turns on auto-merge in every repo of this project, with today's rule (two-way, small, every check green) and the owner's locks. You can still turn one repo off in Settings.", tableName: "ProjectRules", bundle: .cherry)
                        .font(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: autoMergeFeature) { Text("Feature branch auto-merge", tableName: "ProjectRules", bundle: .cherry) }
                        .toggleStyle(.switch)
                    Text("Merges PRs with green required checks when the base is outside main and the repo's default branch.", tableName: "ProjectRules", bundle: .cherry)
                        .font(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: refactor) { Text("Refactor after each delivery", tableName: "ProjectRules", bundle: .cherry) }
                        .toggleStyle(.switch)
                    Text("When a delivery ends, an agent creates and dispatches one card that improves only the code that delivery changed.", tableName: "ProjectRules", bundle: .cherry)
                        .font(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: lint) { Text("Lint required", tableName: "ProjectRules", bundle: .cherry) }
                        .toggleStyle(.switch)
                    Text("A card is ready only with the repo's lint green. A repo without lint gets a card to set one up.", tableName: "ProjectRules", bundle: .cherry)
                        .font(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Every agent of this project follows these lines. They never override AGENTS.md or the card.", tableName: "ProjectRules", bundle: .cherry)
                    .font(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                TextEditor(text: text)
                    .font(.system(size: 13)).scrollContentBackground(.hidden).padding(6)
                    .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 8))
                    .frame(height: 180).focused($editing)
                    .accessibilityLabel(Text("Project rules", tableName: "ProjectRules", bundle: .cherry))
                HStack {
                    Spacer()
                    Text(verbatim: screen?.count ?? "").font(.system(size: 12)).monospacedDigit()
                        .foregroundStyle((screen?.blocking.isEmpty ?? true) ? Color.soft : Color.amber)
                }
            }

            notes

            HStack {
                Spacer()
                Button(String(localized: "Cancel", table: "Common", bundle: .cherry)) { close() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Save", table: "Common", bundle: .cherry)) { model.saveProjectRules() }
                    .keyboardShortcut(.defaultAction).disabled(!(screen?.canSave ?? false))
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 480)
        .dismissOnOutsideClick(id: "project-rules-sheet", kind: .sheet, zOrder: PanelLayer.sheet) { close() }
        .onAppear { editing = true }
    }

    /// What blocks the save, what only warns, and the last save's problem: all in amber.
    @ViewBuilder private var notes: some View {
        let blocking = (screen?.blocking ?? []).map(shown), warnings = screen?.warnings ?? []
        if !blocking.isEmpty || !warnings.isEmpty || screen?.problem != nil {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(blocking, id: \.self) { item in
                    Label(String(localized: "Can't save: \(item)", table: "ProjectRules", bundle: .cherry), systemImage: "exclamationmark.octagon.fill")
                }
                ForEach(warnings, id: \.self) { item in
                    Label(String(localized: "Check this rule: \(item)", table: "ProjectRules", bundle: .cherry), systemImage: "exclamationmark.triangle.fill")
                }
                if let problem = screen?.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").textSelection(.enabled)
                }
            }
            .font(.callout).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// CherryCore keeps the length reason in English for machines; the sheet shows it translated.
    private func shown(_ reason: String) -> String {
        guard reason == "longer than \(projectRulesLimit) characters" else { return reason }
        return String(localized: "longer than \(projectRulesLimit) characters", table: "ProjectRules", bundle: .cherry)
    }

    private func close() {
        model.closeProjectRules()
        dismiss()
    }
}

extension View {
    /// CF-413: the project's hover card on a sidebar row. Opens on mouse hover only, never on keyboard focus.
    /// A nil project (the "All Projects" row) has no card.
    @ViewBuilder func projectHoverCard(_ project: String?) -> some View {
        if let project { modifier(ProjectHoverCardHost(project: project)) } else { self }
    }
}

/// Drives the popover with CherryCore's `HoverCardTimer`: every hover event goes to the timer, and a task wakes at its
/// `nextDeadline` to settle it. Esc and a click outside close the card at once (WCAG 1.4.13).
private struct ProjectHoverCardHost: ViewModifier {
    let project: String
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // A popover is its own window and does not inherit the text size, so the row hands it on (CF-427).
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var timer = HoverCardTimer()
    @State private var open = false
    @State private var wake: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onHover { send($0 ? .enterRow : .leaveRow) }
            .popover(isPresented: Binding(get: { open }, set: { if !$0, open { send(.clickOutside) } }), arrowEdge: .trailing) {
                ProjectHoverCardView(card: model.projectCard(project), canRemoveRepo: model.canRemoveGitHubRepo, choose: { action in
                    send(.actionChosen)
                    let effect = projectCardEffect(action, project: project)
                    Task { @MainActor in model.runProjectCardEffect(effect) }
                }, replaceRepo: { repo in
                    send(.actionChosen)
                    Task { @MainActor in model.openGitHubRepoPicker(project: project, replacing: repo) }
                }, removeRepo: { repo in
                    send(.actionChosen)
                    Task { @MainActor in model.requestGitHubRepoRemoval(repo, project: project) }
                }, maxHeight: Self.maxCardHeight)
                .environment(\.dynamicTypeSize, typeSize)
                .onHover { send($0 ? .enterCard : .leaveCard) }
                .onExitCommand { send(.escape) }
                // No `keepsOpenAcrossApps()`: a click in another app is a click outside, and this card closes on it at once.
            }
            .onDisappear { wake?.cancel() }
    }

    /// Two thirds of the screen's usable height: the popover then fits above or below the row wherever it sits.
    @MainActor private static var maxCardHeight: CGFloat {
        ((NSScreen.main?.visibleFrame.height ?? 800) * 2 / 3).rounded()
    }

    private func send(_ event: HoverCardEvent) {
        timer.handle(event, at: Date())
        settle()
    }

    private func settle() {
        let now = Date()
        if open != timer.isOpen(at: now) {
            // CF-427: with Reduce Motion on, the card appears and goes without the slide.
            var change = Transaction()
            change.disablesAnimations = reduceMotion
            withTransaction(change) { open = timer.isOpen(at: now) }
        }
        wake?.cancel()
        guard let deadline = timer.nextDeadline else { wake = nil; return }
        wake = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            timer.tick(at: Date())
            settle()
        }
    }
}

/// The card itself (CF-427): the project as a heading, what helps to decide (repos, active cards, rules), then the actions,
/// with Delete… apart from the everyday row. A fixed width keeps it the same size from project to project; text styles
/// follow the system's text size.
private struct ProjectHoverCardView: View {
    let card: HoverCardContent
    let canRemoveRepo: Bool
    let choose: (ProjectCardAction) -> Void
    let replaceRepo: (String) -> Void
    let removeRepo: (String) -> Void
    /// The tallest the card may be: what the screen leaves, so the actions never fall off it.
    var maxHeight: CGFloat = .infinity
    @Environment(\.dynamicTypeSize) private var typeSize

    static let width: CGFloat = CGFloat(HoverCardLayout.width)

    /// macOS text styles keep one size, so the card follows the Dynamic Type setting itself.
    private var scale: CGFloat {
        CGFloat(hoverCardTextScale(step: DynamicTypeSize.allCases.firstIndex(of: typeSize) ?? 3))
    }
    private func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: (size * scale).rounded(), weight: weight) }
    /// At the accessibility sizes long text wraps instead of being cut.
    private var big: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        // As it is when it fits; taller than the room the screen leaves, the whole card scrolls, the title first, so
        // nothing is squeezed and every action can be reached.
        ViewThatFits(in: .vertical) {
            content
            ScrollView(.vertical) { content }
        }
        .controlSize(.regular)
        .frame(width: Self.width, alignment: .leading)
        .frame(maxHeight: maxHeight)
    }

    /// The information, then the common actions, then Delete… on its own row.
    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            info
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                // Side by side in a row (wrapping onto another row if needed); at the accessibility sizes the buttons always stack.
                if big {
                    VStack(alignment: .leading, spacing: 6) { commonButtons }
                } else {
                    FlowLayout(spacing: CGFloat(HoverCardLayout.buttonSpacing)) { commonButtons }
                }

                if let delete = card.destructiveAction {
                    Divider()
                    Button(role: .destructive) { choose(delete) } label: {
                        Label { Text(verbatim: title(delete)).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "trash") }
                            .font(font(13)).hoverCardButtonLabel(.of(delete), big: big)
                    }
                    .buttonStyle(SoftButton(radius: CGFloat(SoftButtonPaint.radius)))
                    .accessibilityLabel(Text(verbatim: title(delete)))
                }
            }
        }
        .padding(CGFloat(HoverCardLayout.padding))
        .frame(width: Self.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The project as a heading, then what helps to decide: repos, active cards, rules.
    private var info: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: card.project).font(font(14, .semibold)).lineLimit(big ? 3 : 1).truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)

            if !card.facts.isEmpty {
                // Label and value side by side; at the accessibility sizes the value goes under its label.
                Group {
                    if big {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(card.facts, id: \.kind) { fact in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: label(fact)).foregroundStyle(Color.soft)
                                    factValue(fact)
                                }
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityElement(children: fact.kind == .repos ? .contain : .combine)
                            }
                        }
                    } else {
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                            ForEach(card.facts, id: \.kind) { fact in
                                GridRow {
                                    Text(verbatim: label(fact)).foregroundStyle(Color.soft).gridColumnAlignment(.leading).fixedSize()
                                    factValue(fact)
                                }
                                .accessibilityElement(children: fact.kind == .repos ? .contain : .combine)
                            }
                        }
                    }
                }
                .font(font(13))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Rules", tableName: "ProjectRules", bundle: .cherry).font(font(11, .semibold)).foregroundStyle(Color.soft)
                ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line).font(font(13)).lineLimit(big ? 4 : 2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private func factValue(_ fact: HoverCardFact) -> some View {
        if fact.kind == .repos {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(fact.repoLinks, id: \.name) { repo in
                    VStack(alignment: .leading, spacing: 2) {
                        Link(destination: repo.url) {
                            Text(verbatim: repo.name).fixedSize(horizontal: false, vertical: true)
                        }
                        if canRemoveRepo {
                            FlowLayout(spacing: CGFloat(HoverCardLayout.buttonSpacing)) {
                                if card.commonActions.contains(.addRepo) {
                                    Button { replaceRepo(repo.name) } label: {
                                        Text("Replace", tableName: "ProjectRepos", bundle: .cherry)
                                    }
                                    .accessibilityLabel(Text("Replace \(repo.name)", tableName: "ProjectRepos", bundle: .cherry))
                                }
                                Button(role: .destructive) { removeRepo(repo.name) } label: {
                                    Text("Remove", tableName: "ProjectRepos", bundle: .cherry)
                                }
                                .accessibilityLabel(Text("Remove \(repo.name)", tableName: "ProjectRepos", bundle: .cherry))
                            }
                        }
                    }
                }
            }
        } else {
            Text(verbatim: fact.value).lineLimit(big ? 3 : 1).truncationMode(.middle).monospacedDigit()
        }
    }

    @ViewBuilder private var commonButtons: some View {
        // The sidebar's buttons (CF-480); Rules… is the primary action (semibold), the others secondary.
        ForEach(card.commonActions, id: \.self) { action in
            Button { choose(action) } label: { buttonText(action).hoverCardButtonLabel(.of(action), big: big) }
                .buttonStyle(SoftButton(radius: CGFloat(SoftButtonPaint.radius))).accessibilityLabel(Text(verbatim: title(action)))
        }
    }

    private func buttonText(_ action: ProjectCardAction) -> some View {
        Text(verbatim: title(action)).font(font(13)).lineLimit(2).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func label(_ fact: HoverCardFact) -> String {
        switch fact.kind {
        case .repos: String(localized: "GitHub repositories", table: "ProjectRepos", bundle: .cherry)
        case .folders: fact.count == 1 ? String(localized: "Folder", table: "ProjectRules", bundle: .cherry)
                                       : String(localized: "Folders", table: "ProjectRules", bundle: .cherry)
        case .activeCards: String(localized: "Active cards", table: "ProjectRules", bundle: .cherry)
        }
    }

    private func title(_ action: ProjectCardAction) -> String {
        switch action {
        case .rules: String(localized: "Rules…", table: "ProjectRules", bundle: .cherry)
        case .credentials: String(localized: "Credentials…", table: "Credentials", bundle: .cherry)
        case .rename: String(localized: "Rename…", table: "ProjectRules", bundle: .cherry)
        case .addRepo: String(localized: "Add repository…", table: "ProjectRepos", bundle: .cherry)
        case .delete: String(localized: "Delete…", table: "ProjectRules", bundle: .cherry)
        }
    }
}

extension View {
    /// The inside of a hover card button (CF-480): the sidebar rows' padding, at least 28 pt tall, and the role's text.
    /// The shape, hover, press and focus ring come from `SoftButton`, the style of Overview, Decisions and the projects.
    func hoverCardButtonLabel(_ role: HoverCardButtonRole, big: Bool) -> some View {
        let paint = HoverCardButtonPaint.of(role)
        return fontWeight(paint.semibold ? .semibold : nil)
            .foregroundStyle(Color(paint.text))
            .padding(.horizontal, CGFloat(HoverCardLayout.buttonHorizontalPadding)).padding(.vertical, big ? 7 : 5)
            .frame(minHeight: 28)
    }
}
