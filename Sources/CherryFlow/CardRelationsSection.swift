import CherryCore
import SwiftUI

/// Displays a card's current repositories and dependencies inside `TaskDetail` and lets the user add, remove and save them (CF-504).
struct CardRelationsSection: View {
    let task: TaskItem
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Repositories & dependencies", tableName: "CardRelations", bundle: .cherry)
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if model.canEditCardRelations, model.cardRelationsDraft(for: task.id) == nil {
                    Button(String(localized: "Edit", table: "CardRelations", bundle: .cherry)) {
                        model.beginEditingCardRelations(for: task)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            }
            if let draft = model.cardRelationsDraft(for: task.id) {
                editor(draft)
            } else {
                summary
            }
        }
    }

    // MARK: Read mode

    private var summary: some View {
        let repos = model.displayedCardRepos(for: task)
        let deps = model.displayedCardDependencies(for: task)
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Repositories", tableName: "CardRelations", bundle: .cherry)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.soft)
                if repos.isEmpty {
                    Text("None", tableName: "CardRelations", bundle: .cherry)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.soft)
                } else {
                    FlowLayout(spacing: 6) {
                        ForEach(repos, id: \.self) { repo in
                            Text(verbatim: repo)
                                .font(.system(size: 12, weight: .medium))
                                .textSelection(.enabled)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.09), in: .rect(cornerRadius: 8))
                                .fixedSize()
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Dependencies", tableName: "CardRelations", bundle: .cherry)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.soft)
                if deps.isEmpty {
                    Text("None", tableName: "CardRelations", bundle: .cherry)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.soft)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(deps, id: \.self) { dep in
                            readDependencyRow(dep)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func readDependencyRow(_ dep: String) -> some View {
        let title = model.cardDependencyTitle(for: dep, task: task)
        let known = model.isKnownCardDependency(dep, for: task)
        let row = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: dep)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(known ? Color.white : Color.amber)
            if let title {
                Text(verbatim: title)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.soft)
                    .lineLimit(1)
            } else if !known {
                Text("Not found", tableName: "CardRelations", bundle: .cherry)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.amber)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.07), in: .rect(cornerRadius: 8))

        if let targetID = model.cardDependencyTaskID(for: dep, task: task) {
            Button { model.openTask = targetID } label: { row }
                .buttonStyle(.plain)
        } else {
            row
        }
    }

    // MARK: Edit mode

    private func editor(_ draft: CardRelationsDraft) -> some View {
        let busy = draft.saving || model.busyCards.contains(task.id)
        let repoOptions = model.cardRelationRepoPickerOptions(for: task, excluding: draft.repos)
        let depOptions = model.cardRelationDependencyPickerOptions(for: task, excluding: draft.dependencies)
        let cardProblem = draft.saveError ?? draft.validationError ?? model.liveCardRelationsValidationProblem(for: task)

        return VStack(alignment: .leading, spacing: 14) {
            reposEditor(draft, options: repoOptions, busy: busy)
            dependenciesEditor(draft, options: depOptions, busy: busy)
            if let cardProblem {
                errorNote(cardProblem)
            }
            HStack(spacing: 8) {
                if draft.saving {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(String(localized: "Cancel", table: "Common", bundle: .cherry)) {
                    model.cancelEditingCardRelations(for: task.id)
                }
                .buttonStyle(.glass)
                .disabled(draft.saving)
                Button(String(localized: "Save", table: "Common", bundle: .cherry)) {
                    model.saveCardRelations(for: task)
                }
                .buttonStyle(.glassProminent)
                .tint(Color.cherry)
                .disabled(busy || !draft.canAttemptSave)
            }
            .controlSize(.regular)
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 12))
    }

    private func reposEditor(
        _ draft: CardRelationsDraft,
        options: (project: [String], other: [String]),
        busy: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Repositories", tableName: "CardRelations", bundle: .cherry)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.soft)
                Spacer()
                if !options.project.isEmpty || !options.other.isEmpty {
                    Menu {
                        if !options.project.isEmpty {
                            Section(String(localized: "This project", table: "CardRelations", bundle: .cherry)) {
                                ForEach(options.project, id: \.self) { repo in
                                    Button(repo) { model.addCardRelationRepo(repo, to: task.id) }
                                }
                            }
                        }
                        if !options.other.isEmpty {
                            Section(String(localized: "Other repositories", table: "CardRelations", bundle: .cherry)) {
                                ForEach(options.other, id: \.self) { repo in
                                    Button(repo) { model.addCardRelationRepo(repo, to: task.id) }
                                }
                            }
                        }
                    } label: {
                        Text("Pick repository", tableName: "CardRelations", bundle: .cherry)
                            .font(.system(size: 12))
                    }
                    .controlSize(.small)
                    .disabled(busy)
                }
            }
            if draft.repos.isEmpty {
                Text("None", tableName: "CardRelations", bundle: .cherry)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.soft)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(draft.repos, id: \.self) { repo in
                        HStack(spacing: 6) {
                            Text(verbatim: repo)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button {
                                model.removeCardRelationRepo(repo, from: task.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Color.soft)
                            }
                            .buttonStyle(.plain)
                            .disabled(busy)
                            .accessibilityLabel(String(localized: "Remove \(repo)", table: "CardRelations", bundle: .cherry))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 8))
                    }
                }
            }
            HStack(spacing: 6) {
                TextField(
                    text: Binding(
                        get: { model.cardRelationsDraft(for: task.id)?.repoInput ?? "" },
                        set: { model.updateCardRelationRepoInput($0, for: task.id) }
                    ),
                    prompt: Text(verbatim: "owner/repo")
                ) {
                    Text("Add repository", tableName: "CardRelations", bundle: .cherry)
                }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .disabled(busy)
                .onSubmit { model.addCardRelationRepoInput(to: task.id) }
                .accessibilityLabel(String(localized: "Add repository", table: "CardRelations", bundle: .cherry))
                Button(String(localized: "Add", table: "CardRelations", bundle: .cherry)) {
                    model.addCardRelationRepoInput(to: task.id)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .disabled(busy || draft.repoInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error = draft.repoError {
                errorNote(error)
            }
        }
    }

    private func dependenciesEditor(
        _ draft: CardRelationsDraft,
        options: (project: [CardDependencyOption], other: [CardDependencyOption]),
        busy: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Dependencies", tableName: "CardRelations", bundle: .cherry)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.soft)
                Spacer()
                if !options.project.isEmpty || !options.other.isEmpty {
                    Menu {
                        if !options.project.isEmpty {
                            Section(String(localized: "This project", table: "CardRelations", bundle: .cherry)) {
                                ForEach(options.project.prefix(30)) { item in
                                    Button {
                                        model.addCardRelationDependency(item.id, to: task)
                                    } label: {
                                        Text(verbatim: "\(item.id) · \(item.title)")
                                    }
                                }
                            }
                        }
                        if !options.other.isEmpty {
                            Section(String(localized: "Other projects", table: "CardRelations", bundle: .cherry)) {
                                ForEach(options.other.prefix(30)) { item in
                                    Button {
                                        model.addCardRelationDependency(item.id, to: task)
                                    } label: {
                                        Text(verbatim: "\(item.id) · \(item.title)")
                                    }
                                }
                            }
                        }
                    } label: {
                        Text("Pick card", tableName: "CardRelations", bundle: .cherry)
                            .font(.system(size: 12))
                    }
                    .controlSize(.small)
                    .disabled(busy)
                }
            }
            if draft.dependencies.isEmpty {
                Text("None", tableName: "CardRelations", bundle: .cherry)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.soft)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(draft.dependencies, id: \.self) { dep in
                        let title = model.cardDependencyTitle(for: dep, task: task)
                        let known = model.isKnownCardDependency(dep, for: task)
                        HStack(spacing: 6) {
                            Text(verbatim: dep)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(known ? Color.white : Color.amber)
                            if let title {
                                Text(verbatim: title)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.soft)
                                    .lineLimit(1)
                            } else if !known {
                                Text("Not found", tableName: "CardRelations", bundle: .cherry)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.amber)
                            }
                            Spacer(minLength: 4)
                            Button {
                                model.removeCardRelationDependency(dep, from: task.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Color.soft)
                            }
                            .buttonStyle(.plain)
                            .disabled(busy)
                            .accessibilityLabel(String(localized: "Remove \(dep)", table: "CardRelations", bundle: .cherry))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 8))
                    }
                }
            }
            HStack(spacing: 6) {
                TextField(
                    text: Binding(
                        get: { model.cardRelationsDraft(for: task.id)?.dependencyInput ?? "" },
                        set: { model.updateCardRelationDependencyInput($0, for: task.id) }
                    ),
                    prompt: Text(verbatim: "CF-12")
                ) {
                    Text("Add dependency", tableName: "CardRelations", bundle: .cherry)
                }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .disabled(busy)
                .onSubmit { model.addCardRelationDependencyInput(to: task) }
                .accessibilityLabel(String(localized: "Add dependency", table: "CardRelations", bundle: .cherry))
                Button(String(localized: "Add", table: "CardRelations", bundle: .cherry)) {
                    model.addCardRelationDependencyInput(to: task)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .disabled(busy || draft.dependencyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error = draft.dependencyError {
                errorNote(error)
            }
        }
    }

    private func errorNote(_ text: String) -> some View {
        Label {
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .font(.system(size: 12))
        .foregroundStyle(Color.amber)
    }
}
