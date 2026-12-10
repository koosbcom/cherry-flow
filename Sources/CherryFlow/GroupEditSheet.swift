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
    private var kind: String { edit.feature == nil ? "project" : "feature" }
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
            Text(renaming ? "Rename the \(kind) \(old)" : "Delete the \(kind) \(old)?")
                .font(.system(size: 20, weight: .semibold)).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if renaming {
                TextField("Name", text: $name).textFieldStyle(.roundedBorder).font(.system(size: 15)).focused($focused)
                    .onSubmit { if canRename { run() } }
                Text(renameNote).font(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 6) { ForEach(deleteNotes, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) } }
                    .font(.callout)
                if counts.running > 0 {
                    Text(counts.running == 1 ? "1 card is being worked on now. Its agent stops when the card is discarded." : "\(counts.running) cards are being worked on now. Their agents stop when the cards are discarded.")
                        .font(.callout).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let shown = problem ?? nameProblem { Text(shown).font(.callout).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if model.groupBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.groupBusy)
                if renaming {
                    Button("Rename") { run() }.keyboardShortcut(.defaultAction).disabled(!canRename)
                } else {
                    Button("Delete", role: .destructive) { run() }.tint(Color.cherry).disabled(model.groupBusy) // no Return shortcut: deleting takes a click
                }
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 440)
        .interactiveDismissDisabled(model.groupBusy)
        .onAppear { focused = renaming }
    }

    private var canRename: Bool { !unchanged && nameProblem == nil && !model.groupBusy }

    private var renameNote: String {
        let n = counts.all == 1 ? "1 card" : "\(counts.all) cards"
        return edit.feature == nil
            ? "The title of every card in \(old) is rewritten, Done ones too: \(n). A name another project uses already joins the two."
            : "Every card of \(old) is renamed, Done ones too: \(n). A name another feature of \(edit.project) uses already joins the two."
    }

    private var deleteNotes: [String] {
        let open = counts.open == 1 ? "1 open card goes" : "\(counts.open) open cards go"
        var lines = [counts.open == 0 ? "No open card is left to discard." : "\(open) to Discarded. You can move any of them back from there."]
        lines.append("Done cards stay, so history and estimates keep them.")
        if counts.deliverables > 0 { lines.append(counts.deliverables == 1 ? "Its deliverable is deleted. Accepted ones stay." : "\(counts.deliverables) deliverables not yet accepted are deleted. Accepted ones stay.") }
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
                Button("Rename Feature…") { model.groupEdit = .renameFeature(project: project, feature: feature) }
                Divider()
                Button("Delete Feature…", role: .destructive) { model.groupEdit = .deleteFeature(project: project, feature: feature) }
            }
        } else if model.canEditGroup(project: project) {
            Button("Rename Project…") { model.groupEdit = .renameProject(project) }
            Divider()
            Button("Delete Project…", role: .destructive) { model.groupEdit = .deleteProject(project) }
        }
    }
}
