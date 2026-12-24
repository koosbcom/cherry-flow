import AppKit
import SwiftUI
import CherryCore

// Repos opens with the saved selection and GitHub search, then shows setup for a new or replacement repo.

struct AddRepoSheet: View {
    @Environment(AppModel.self) private var model
    @State private var refused: [String] = []
    @State private var picker = GitHubPickerState()
    @State private var selection: [GitHubRepo] = []
    @State private var reload = 0
    @State private var removalProblem: String?

    var body: some View {
        VStack(spacing: 0) {
            if let d = model.repoDraft, d.choosingGitHub == true {
                githubPicker(d)
            } else if let d = model.repoDraft {
                let started = !d.steps.isEmpty || d.foldersSaved
                Form {
                    Section {
                        sheetTitle(d).font(.headline)
                        sheetSubtitle(d).font(.callout).foregroundStyle(.secondary)
                    }
                    if !started {
                        rows(d)
                    } else {
                        if d.foldersSaved && !d.plainFolders.isEmpty { savedFolders(d) }
                        if !d.steps.isEmpty { checklist(d) }
                    }
                }
                .formStyle(.grouped)
                bar(d)
            }
        }
        .frame(width: 620, height: 560)
    }

    private func githubPicker(_ d: RepoDraft) -> some View {
        let step = model.step9(d.project)
        let refusal = addRepoRefusal(model.addRepoGate(d.project, allowUnregistered: true), project: d.project)
        let single = Binding(get: { selection }, set: { selection = Array($0.suffix(1)) })
        return VStack(alignment: .leading, spacing: 12) {
            if d.replacingGitHubRepo == nil {
                Text("Repos", tableName: "ProjectRepos", bundle: .cherry).font(.headline)
                Text(verbatim: d.project).foregroundStyle(.secondary)
                selectedRepos(step.selectedGitHubRepos, draft: d, canReplace: refusal == nil)
                Divider()
            } else {
                sheetTitle(d).font(.headline)
            }
            if let refusal {
                Text(verbatim: refusal).font(.callout).foregroundStyle(Color.amber)
            } else {
                GitHubRepoPicker(state: picker, selection: single, excludedNames: Set(step.selectedGitHubRepos.map { $0.lowercased() })) { reload += 1 }
            }
            Spacer(minLength: 0)
            pickerButtons(d, canContinue: refusal == nil && (selection.first.map { !step.hasGitHubRepo($0.fullName) } ?? false))
        }
        .padding(20)
        .task(id: reload) {
            guard refusal == nil else { return }
            await picker.load(sample: model.sample)
            guard !Task.isCancelled, case .repos(let available) = picker.result else { return }
            selection = selection.compactMap { picked in
                available.first { $0.fullName.lowercased() == picked.fullName.lowercased() }
            }
        }
    }

    @ViewBuilder private func selectedRepos(_ repos: [String], draft: RepoDraft, canReplace: Bool) -> some View {
        Text("Selected repos", tableName: "ProjectRepos", bundle: .cherry)
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
        if repos.isEmpty {
            Text("No repos selected.", tableName: "ProjectRepos", bundle: .cherry).foregroundStyle(.secondary)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(repos, id: \.self) { repo in selectedRepoRow(repo, draft: draft, canReplace: canReplace) }
                }
                .padding(.horizontal, 4)
            }
            .frame(height: min(CGFloat(repos.count) * 32, 126))
        }
        if let removalProblem {
            Text(verbatim: removalProblem).font(.callout).foregroundStyle(Color.amber)
        }
    }

    private func selectedRepoRow(_ repo: String, draft: RepoDraft, canReplace: Bool) -> some View {
        let selected = Binding(get: { model.step9(draft.project).hasGitHubRepo(repo) }, set: { checked in
            guard !checked else { return }
            removalProblem = model.requestGitHubRepoRemoval(repo, project: draft.project)
        })
        return HStack {
            Toggle(isOn: selected) { Text(verbatim: repo) }
                .toggleStyle(.checkbox)
            Spacer()
            if canReplace {
                Button(String(localized: "Replace", table: "ProjectRepos", bundle: .cherry)) {
                    selection = []
                    model.chooseGitHubRepoReplacement(repo, draft: draft.id)
                }
                .accessibilityLabel(Text("Replace \(repo)", tableName: "ProjectRepos", bundle: .cherry))
            }
        }
        .disabled(!model.canRemoveGitHubRepo)
        .help(model.canRemoveGitHubRepo ? "" : String(localized: "Load the CherryAgent board before removing a repository.", table: "ProjectRepos", bundle: .cherry))
    }

    private func pickerButtons(_ d: RepoDraft, canContinue: Bool) -> some View {
        HStack {
            Spacer()
            if d.replacingGitHubRepo != nil {
                Button(String(localized: "Back", table: "ProjectRepos", bundle: .cherry)) {
                    selection = []
                    model.chooseGitHubRepoReplacement(nil, draft: d.id)
                }
            }
            Button(String(localized: "Close", table: "Common", bundle: .cherry)) { model.closeAddRepo() }
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "Continue", table: "ProjectRepos", bundle: .cherry)) {
                if let repo = selection.first { model.chooseGitHubRepo(repo, draft: d.id) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!canContinue)
        }
    }

    @ViewBuilder private func sheetTitle(_ d: RepoDraft) -> some View {
        if let old = d.replacingGitHubRepo {
            Text("Replace \(old)", tableName: "ProjectRepos", bundle: .cherry)
        } else if d.choosingGitHub != nil {
            Text("Add a repository to \(d.project)", tableName: "ProjectRepos", bundle: .cherry)
        } else if d.repos.isEmpty && !d.plainFolders.isEmpty {
            Text("Add folders to \(d.project)", tableName: "AddRepo", bundle: .cherry)
        } else if !d.repos.isEmpty && !d.plainFolders.isEmpty {
            Text("Add folders and repos to \(d.project)", tableName: "AddRepo", bundle: .cherry)
        } else {
            Text("Add repos to \(d.project)", tableName: "AddRepo", bundle: .cherry)
        }
    }

    @ViewBuilder private func sheetSubtitle(_ d: RepoDraft) -> some View {
        if let repo = d.replacingGitHubRepo, let alert = repoRemovalAlert(repo: repo, openCards: model.openRepoCards(repo, project: d.project)) {
            Text(verbatim: alert.message).foregroundStyle(Color.amber)
            Text("Work on these cards will pause.", tableName: "ProjectRepos", bundle: .cherry)
                .foregroundStyle(Color.amber)
        } else if d.choosingGitHub != nil {
            EmptyView()
        } else if d.repos.isEmpty && !d.plainFolders.isEmpty {
            Text("These folders are linked to the project without Git.", tableName: "AddRepo", bundle: .cherry)
        } else {
            Text("Only the repo's own steps run: its project, vault and settings stay as they are.", tableName: "AddRepo", bundle: .cherry)
        }
    }

    // MARK: Before Add

    @ViewBuilder private func rows(_ d: RepoDraft) -> some View {
        let problems = model.repoRowProblems(d)
        let folderProblems = model.repoFolderProblems(d)
        if d.repos.isEmpty && d.plainFolders.isEmpty {
            Section { Text("No git repo in the picked folders.", tableName: "AddRepo", bundle: .cherry).foregroundStyle(Color.amber) }
        }
        ForEach(d.plainFolders, id: \.self) { folder in
            Section(URL(fileURLWithPath: folder).lastPathComponent) {
                LabeledContent(String(localized: "Folder", table: "AddRepo", bundle: .cherry)) {
                    Text(verbatim: folder).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                }
                Text("Linked without Git; appears in \(d.project).", tableName: "AddRepo", bundle: .cherry)
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(folderProblems[folder] ?? [], id: \.self) { p in
                    Label(p, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(Color.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        ForEach(d.repos, id: \.rulesKey) { r in
            Section(r.folder.isEmpty ? r.github : URL(fileURLWithPath: r.folder).lastPathComponent) {
                if !r.folder.isEmpty {
                    LabeledContent(String(localized: "Folder", table: "AddRepo", bundle: .cherry)) {
                        Text(verbatim: r.folder).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    }
                }
                if hasNoOrigin(r, d) {
                    Toggle(String(localized: "Create on GitHub", table: "AddRepo", bundle: .cherry), isOn: binding(r, \.createRemote))
                }
                if r.createRemote {
                    TextField(String(localized: "Name on GitHub", table: "AddRepo", bundle: .cherry), text: binding(r, \.github),
                              prompt: Text(verbatim: "owner/name"))
                } else {
                    LabeledContent(String(localized: "Name on GitHub", table: "AddRepo", bundle: .cherry)) { Text(verbatim: r.github).textSelection(.enabled) }
                }
                TextField(String(localized: "Base branch", table: "AddRepo", bundle: .cherry), text: binding(r, \.baseBranch))
                Toggle(String(localized: "Require CI", table: "AddRepo", bundle: .cherry), isOn: binding(r, \.requireCi))
                ForEach(problems[r.github] ?? [], id: \.self) { p in
                    Label(p, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(Color.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        let general = (d.repos.isEmpty ? [] : model.repoPickProblems) + refused
        if !general.isEmpty {
            Section {
                ForEach(general, id: \.self) { p in Text(p).font(.callout).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }

    private func hasNoOrigin(_ r: SheetRepo, _ d: RepoDraft) -> Bool {
        // Only a repo with no origin at all: one with an origin elsewhere is refused, not created.
        let all: [DetectedRepo] = d.detected.flatMap { [$0] + $0.children }
        guard let found = all.first(where: { $0.folder == r.folder }) else { return false }
        return found.github == nil && found.otherRemote == nil
    }

    private func binding<V>(_ r: SheetRepo, _ path: WritableKeyPath<SheetRepo, V>) -> Binding<V> {
        Binding(get: { model.repoDraft?.repos.first { $0.rulesKey == r.rulesKey }?[keyPath: path] ?? r[keyPath: path] },
                set: { v in
                    guard var row = model.repoDraft?.repos.first(where: { $0.rulesKey == r.rulesKey }) else { return }
                    row[keyPath: path] = v
                    model.editRepoRow(row)
                })
    }

    // MARK: After Add

    private func savedFolders(_ d: RepoDraft) -> some View {
        Section(String(localized: "Folders", table: "AddRepo", bundle: .cherry)) {
            ForEach(d.plainFolders, id: \.self) { folder in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .accessibilityLabel(Text("Done", tableName: "AddRepo", bundle: .cherry))
                        .frame(width: 20, height: 20)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: folder).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                        Text("Added to \(d.project).", tableName: "AddRepo", bundle: .cherry)
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func checklist(_ d: RepoDraft) -> some View {
        Section(String(localized: "Steps", table: "AddRepo", bundle: .cherry)) {
            ForEach(d.steps) { step in RepoStepRow(step: step, sheet: shownSheet(d)) }
        }
    }

    /// The rows as a sheet, so a step's title names the branch that is pushed.
    private func shownSheet(_ d: RepoDraft) -> ProjectSheet {
        var s = ProjectSheet(name: d.project, business: d.project)
        s.repos = d.repos
        return s
    }

    // MARK: The bar

    private func bar(_ d: RepoDraft) -> some View {
        let started = !d.steps.isEmpty || d.foldersSaved
        let stepsDone = !d.steps.isEmpty && d.steps.allSatisfy { if case .done = $0.state { true } else if case .skipped = $0.state { true } else { false } }
        let finished = (d.repos.isEmpty && d.foldersSaved) || stepsDone
        let empty = d.repos.isEmpty && d.plainFolders.isEmpty
        let blocked = empty
            || model.repoRowProblems(d).values.contains { !$0.isEmpty }
            || model.repoFolderProblems(d).values.contains { !$0.isEmpty }
            || (!d.repos.isEmpty && !model.repoPickProblems.isEmpty)
        return HStack {
            if let busy = model.repoBusy {
                ProgressView().controlSize(.small)
                Text(busy).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if !started, d.choosingGitHub == false {
                Button(String(localized: "Back", table: "ProjectRepos", bundle: .cherry)) {
                    refused = []
                    model.reopenGitHubRepoPicker(draft: d.id)
                }
                .disabled(model.repoBusy != nil)
            }
            Button(finished ? String(localized: "Done", table: "AddRepo", bundle: .cherry) : String(localized: "Close", table: "Common", bundle: .cherry)) {
                if finished, d.choosingGitHub != nil {
                    selection = []
                    refused = []
                    removalProblem = nil
                    model.resetProjectRepos(d.project)
                } else {
                    model.closeAddRepo()
                }
            }
            .keyboardShortcut(.cancelAction)
            if !started {
                Button(submitTitle(d)) {
                    Task { refused = await model.addRepos() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(blocked || model.repoBusy != nil)
                .help(blocked ? String(localized: "Fix the problems under the repos first", table: "AddRepo", bundle: .cherry)
                              : submitHelp(d))
            }
        }
        .padding(16)
    }

    private func submitTitle(_ draft: RepoDraft) -> String {
        if draft.replacingGitHubRepo != nil { return String(localized: "Replace", table: "ProjectRepos", bundle: .cherry) }
        return String(localized: "Add", table: "AddRepo", bundle: .cherry)
    }

    private func submitHelp(_ draft: RepoDraft) -> String {
        if draft.choosingGitHub != nil {
            return String(localized: "Prepare the project workspace and register the repository with the dispatcher", table: "ProjectRepos", bundle: .cherry)
        }
        return String(localized: "Runs only this repo's steps; create and push ask first", table: "AddRepo", bundle: .cherry)
    }
}

/// One step: its state, its line, and Approve or Retry where it needs him.
private struct RepoStepRow: View {
    let step: SetupStep
    let sheet: ProjectSheet
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            icon.frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(setupStepTitle(step.kind, sheet: sheet)).fixedSize(horizontal: false, vertical: true)
                if let line {
                    Text(line).font(.callout).foregroundStyle(isFailed ? Color.amber : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            switch step.state {
            case .needsApproval:
                Button(setupApproveTitle(step.kind)) { Task { await model.approveRepoStep(step.id) } }
                    .disabled(model.repoBusy != nil)
            case .failed:
                Button(String(localized: "Retry", table: "AddRepo", bundle: .cherry)) { Task { await model.retryRepoStep(step.id) } }
                    .disabled(model.repoBusy != nil)
            default:
                EmptyView()
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var isFailed: Bool { if case .failed = step.state { true } else { false } }

    @ViewBuilder private var icon: some View {
        switch step.state {
        case .waiting: Image(systemName: "circle").foregroundStyle(.secondary).accessibilityLabel(Text("Waiting", tableName: "AddRepo", bundle: .cherry))
        case .needsApproval: Image(systemName: "hand.raised.fill").foregroundStyle(Color.amber).accessibilityLabel(Text("Needs your approval", tableName: "AddRepo", bundle: .cherry))
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").accessibilityLabel(Text("Done", tableName: "AddRepo", bundle: .cherry))
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Color.amber).accessibilityLabel(Text("Failed", tableName: "AddRepo", bundle: .cherry))
        case .skipped: Image(systemName: "arrow.uturn.forward.circle").foregroundStyle(.secondary).accessibilityLabel(Text("Skipped", tableName: "AddRepo", bundle: .cherry))
        }
    }

    private var line: String? {
        switch step.state {
        case .waiting, .running: nil
        case .needsApproval: setupApprovalNote(step.kind)
        case .done(let s), .failed(let s): s.isEmpty ? nil : s
        case .skipped(let s): s.isEmpty ? String(localized: "Skipped", table: "AddRepo", bundle: .cherry) : String(localized: "Skipped: \(s)", table: "AddRepo", bundle: .cherry)
        }
    }
}
