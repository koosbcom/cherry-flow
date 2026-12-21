import CherryCore
import SwiftUI

/// Renames or deletes a project or a feature (step 5). The cards change in CherryAgent, in one transaction.
/// Deleting discards every open card, running ones too; Done cards and accepted deliverables stay. Renaming rewrites every card, Done too.
struct GroupEditSheet: View {
    let edit: AppModel.GroupEdit
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var problem: String?
    @FocusState private var focused: Bool

    init(edit: AppModel.GroupEdit) {
        self.edit = edit
        _name = State(initialValue: edit.feature ?? edit.project)
    }

    private var old: String { edit.feature ?? edit.project }
    private var renaming: Bool {
        switch edit {
        case .renameProject, .renameFeature: return true
        case .deleteProject, .deleteFeature: return false
        }
    }
    private var counts: AppModel.GroupCounts { model.groupCounts(edit) }
    private var unchanged: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines) == old }
    private var nameProblem: String? { unchanged ? nil : model.renameProblem(edit, to: name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.system(size: 20, weight: .semibold)).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if renaming {
                TextField(String(localized: "Name", table: "Shell", bundle: .cherry), text: $name).textFieldStyle(.roundedBorder).font(.system(size: 15)).focused($focused)
                    .onSubmit { if canRename { run() } }
                Text(renameNote).font(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 6) { ForEach(deleteNotes, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) } }
                    .font(.callout)
                if counts.running > 0 {
                    Text(String(localized: "\(counts.running) cards are being worked on now. Their agents stop when the cards are discarded.", table: "Shell", bundle: .cherry))
                        .font(.callout).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let shown = problem ?? nameProblem { Text(shown).font(.callout).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if model.groupBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button(String(localized: "Cancel", table: "Common", bundle: .cherry)) { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.groupBusy)
                if renaming {
                    Button(String(localized: "Rename", table: "Shell", bundle: .cherry)) { run() }.keyboardShortcut(.defaultAction).disabled(!canRename)
                } else {
                    Button(String(localized: "Delete", table: "Shell", bundle: .cherry), role: .destructive) { run() }.tint(Color.cherry).disabled(model.groupBusy) // no Return shortcut: deleting takes a click
                }
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 440)
        .interactiveDismissDisabled(model.groupBusy)
        .dismissOnOutsideClick(
            id: "group-edit-sheet",
            kind: .sheet,
            zOrder: PanelLayer.sheet,
            canDismiss: { !model.groupBusy }
        ) {
            dismiss()
        }
        .onAppear { focused = renaming }
    }

    private var canRename: Bool { !unchanged && nameProblem == nil && !model.groupBusy }

    private var title: String {
        switch (renaming, edit.feature == nil) {
        case (true, true): String(localized: "Rename the project \(old)", table: "Shell", bundle: .cherry)
        case (true, false): String(localized: "Rename the feature \(old)", table: "Shell", bundle: .cherry)
        case (false, true): String(localized: "Delete the project \(old)?", table: "Shell", bundle: .cherry)
        case (false, false): String(localized: "Delete the feature \(old)?", table: "Shell", bundle: .cherry)
        }
    }

    private var renameNote: String {
        let n = String(localized: "\(counts.all) cards", table: "Shell", bundle: .cherry)
        return edit.feature == nil
            ? String(localized: "The title of every card in \(old) is rewritten, Done ones too: \(n). A name another project uses already joins the two.", table: "Shell", bundle: .cherry)
            : String(localized: "Every card of \(old) is renamed, Done ones too: \(n). A name another feature of \(edit.project) uses already joins the two.", table: "Shell", bundle: .cherry)
    }

    private var deleteNotes: [String] {
        var lines = [counts.open == 0 ? String(localized: "No open card is left to discard.", table: "Shell", bundle: .cherry) : String(localized: "\(counts.open) open cards go to Discarded. You can move any of them back from there.", table: "Shell", bundle: .cherry)]
        lines.append(String(localized: "Done cards stay, so history and estimates keep them.", table: "Shell", bundle: .cherry))
        if counts.deliverables > 0 { lines.append(String(localized: "\(counts.deliverables) deliverables not yet accepted are deleted. Accepted ones stay.", table: "Shell", bundle: .cherry)) }
        return lines
    }

    private func run() {
        problem = nil
        let edit = edit, name = name
        Task {
            var why: String?
            switch edit {
            case .renameProject(let p): why = await model.renameProject(p, to: name)
            case .renameFeature(let p, let f): why = await model.renameFeature(f, in: p, to: name)
            case .deleteProject(let p): why = await model.deleteProject(p)
            case .deleteFeature(let p, let f): why = await model.deleteFeature(f, in: p)
            }
            if let why { problem = why } else { dismiss() }
        }
    }
}

/// The menu items that open the sheet, for a project row or a feature chip.
struct GroupEditMenu: View {
    let project: String
    var feature: String? = nil
    @Environment(AppModel.self) private var model

    var body: some View {
        if let feature {
            if model.canEditGroup(feature: feature) {
                Button(String(localized: "Rename Feature…", table: "Shell", bundle: .cherry)) { model.groupEdit = .renameFeature(project: project, feature: feature) }
                Divider()
                Button(String(localized: "Delete Feature…", table: "Shell", bundle: .cherry), role: .destructive) { model.groupEdit = .deleteFeature(project: project, feature: feature) }
            }
        } else {
            // CF-413: every project has rules, on any board; this is the way to them without hovering.
            Button(String(localized: "Rules…", table: "ProjectRules", bundle: .cherry)) { model.openProjectRules(project: project) }
            if model.canAddRepo(project: project) {
                Button(String(localized: "Add repo…", table: "AddRepo", bundle: .cherry)) { model.openAddRepoFromMain(project: project) }
            }
            if model.canEditGroup(project: project) { projectEditItems }
        }
    }

    @ViewBuilder private var projectEditItems: some View {
        Group {
            Button(String(localized: "Rename Project…", table: "Shell", bundle: .cherry)) { model.groupEdit = .renameProject(project) }
            if model.canOpenCredentials {
                Button(String(localized: "Credentials…", table: "Credentials", bundle: .cherry)) { model.openCredentials(project: project) }
            }
            Divider()
            Button(String(localized: "Delete Project…", table: "Shell", bundle: .cherry), role: .destructive) { model.groupEdit = .deleteProject(project) }
        }
    }
}
