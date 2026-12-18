import CherryCore
import SwiftUI

/// CF-413: the Rules… sheet of one project, drawn over CherryCore's `ProjectRulesScreen`: the GitHub release rule and the
/// owner's free text. What may be saved, the counter, the warnings and the write are all decided there.
struct ProjectRulesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool

    private var screen: ProjectRulesScreen? { model.projectRulesScreen }
    private var project: String { screen?.project ?? "" }

    private var release: Binding<Bool> {
        Binding(get: { model.projectRulesScreen?.release ?? false }, set: { model.projectRulesScreen?.release = $0 })
    }
    private var text: Binding<String> {
        Binding(get: { model.projectRulesScreen?.text ?? "" }, set: { model.projectRulesScreen?.text = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rules for \(project)", tableName: "ProjectRules", bundle: .cherry)
                .font(.system(size: 20, weight: .semibold)).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: release) { Text("Publish a GitHub release when work merges", tableName: "ProjectRules", bundle: .cherry) }
                    .toggleStyle(.switch)
                Text("The release is made with your gh login, so it starts every workflow of the repo that runs on release.", tableName: "ProjectRules", bundle: .cherry)
                    .font(.callout).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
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
    @State private var timer = HoverCardTimer()
    @State private var open = false
    @State private var wake: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onHover { send($0 ? .enterRow : .leaveRow) }
            .popover(isPresented: Binding(get: { open }, set: { if !$0, open { send(.clickOutside) } }), arrowEdge: .trailing) {
                ProjectHoverCardView(card: model.projectCard(project)) { action in
                    send(.actionChosen)
                    // A turn later, so the sheet it may open is not presented while the popover is still closing.
                    let effect = projectCardEffect(action, project: project)
                    Task { @MainActor in model.runProjectCardEffect(effect) }
                }
                .onHover { send($0 ? .enterCard : .leaveCard) }
                .onExitCommand { send(.escape) }
                // No `keepsOpenAcrossApps()`: a click in another app is a click outside, and this card closes on it at once.
            }
            .onDisappear { wake?.cancel() }
    }

    private func send(_ event: HoverCardEvent) {
        timer.handle(event, at: Date())
        settle()
    }

    private func settle() {
        let now = Date()
        if open != timer.isOpen(at: now) { open = timer.isOpen(at: now) }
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

/// The card itself: the project, its rules summary and the actions the board allows.
private struct ProjectHoverCardView: View {
    let card: HoverCardContent
    let choose: (ProjectCardAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: card.project).font(.system(size: 14, weight: .semibold)).lineLimit(1).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line).font(.callout).foregroundStyle(Color.soft).lineLimit(2)
                }
            }
            Divider()
            HStack(spacing: 8) {
                ForEach(card.actions, id: \.self) { action in
                    Button(role: action == .delete ? .destructive : nil) { choose(action) } label: { Text(verbatim: title(action)) }
                }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(minWidth: 240, maxWidth: 360, alignment: .leading)
    }

    private func title(_ action: ProjectCardAction) -> String {
        switch action {
        case .rules: String(localized: "Rules…", table: "ProjectRules", bundle: .cherry)
        case .credentials: String(localized: "Credentials…", table: "Credentials", bundle: .cherry)
        case .rename: String(localized: "Rename…", table: "ProjectRules", bundle: .cherry)
        case .delete: String(localized: "Delete…", table: "ProjectRules", bundle: .cherry)
        }
    }
}
