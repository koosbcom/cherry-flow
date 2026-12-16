import AppKit
import CherryCore
import SwiftUI

// Step 10, part 5: the Add project… window. Shown like New Feature (the whole window, Esc closes and keeps the draft):
// folders and a name, then what the folders say beside the interviewer's question and the sheet, then the setup checklist.
// Pure helpers (titles, facts, what exists) are in AppModel+AddProjectUI10.swift, which the Linux check compiles.
// Glass only on the floating chrome (the header capsules, the question sheet, the sheet panel that seals into a strip, the action
// bar's buttons); what the folders say and the checklist are content on solid panels. Every glass piece goes through `surface()`.

/// What the window's parts share while it is open. Kept out of the model: none of it outlives the window.
@Observable final class AddProjectUI {
    /// What the last Lock refused, in his words.
    var problems: [String] = []
    var showProblems = false
    var askCancel = false
}

/// Where Add project… is, for the track in the header.
private enum AddStage: Int, CaseIterable {
    case folders, interview, sheet, setup
    var title: String {
        switch self {
        case .folders: String(localized: "Folders", table: "AddProject", bundle: .cherry)
        case .interview: String(localized: "Draft", table: "AddProject", bundle: .cherry)
        case .sheet: String(localized: "Sheet", table: "AddProject", bundle: .cherry)
        case .setup: String(localized: "Setup", table: "AddProject", bundle: .cherry)
        }
    }
}

extension AppModel {
    /// The sheet of the open draft as something the window can edit. Nil until detection has drafted it.
    fileprivate var editableSheet: Binding<ProjectSheet>? {
        guard projectDraft?.sheet != nil else { return nil }
        return Binding(get: { self.projectDraft?.sheet ?? ProjectSheet(name: "", business: "") },
                       set: { self.editProjectSheet($0) })
    }

    fileprivate var addStage: AddStage {
        guard let d = projectDraft else { return .folders }
        if d.locked { return .setup }
        return projectQuestion != nil || d.sheet == nil ? .interview : .sheet
    }
}

/// Opens Add project…: from the sidebar, File ▸ Add Project… (⇧⌘N) and Settings ▸ Projects' "+".
/// Add project… in the toolbar: a symbol, its name for VoiceOver, the overflow menu and the tooltip. Says "Continue" when a
/// draft waits (a half-done interview or checklist), like New Feature… does for its drafts.
struct AddProjectButton: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let waiting = model.projectDraft.flatMap { $0.sheet?.name }.flatMap { $0.isEmpty ? nil : $0 }
        Button(waiting.map { String(localized: "Continue adding \($0)…", table: "AddProject", bundle: .cherry) } ?? String(localized: "Add Project…", table: "AddProject", bundle: .cherry), systemImage: "folder.badge.plus") { openAddProject(model) }
            .labelStyle(.iconOnly)
            .help(waiting.map { String(localized: "Continue adding \($0) (⇧⌘N)", table: "AddProject", bundle: .cherry) } ?? String(localized: "Add a project from its folders: detect, a few questions, then set it up (⇧⌘N)", table: "AddProject", bundle: .cherry))
    }
}

@MainActor func openAddProject(_ model: AppModel) {
    if model.featureOpen { model.closeFeatureFlow() } // one full-window flow at a time; New Feature's draft is kept
    model.openTask = nil
    model.loadProjectDraft() // a half-done interview or checklist resumes after a restart
    model.addingProject = true
    model.showWindow()
}

/// Folders only, several at once, none created here.
@MainActor private func chooseProjectFolders() -> [URL] {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = false
    panel.allowsMultipleSelection = true
    panel.message = String(localized: "Choose the project's folder, or one folder per repo", table: "AddProject", bundle: .cherry)
    panel.prompt = String(localized: "Choose", table: "AddProject", bundle: .cherry)
    return panel.runModal() == .OK ? panel.urls : []
}

/// The whole window while a project is added. Esc and ✕ close it; the draft is kept.
struct AddProjectView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @Namespace private var lock
    @Namespace private var track
    @State private var ui = AddProjectUI()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            eyebrow
            problem
            GlassEffectContainer(spacing: 8) {
                ZStack(alignment: .top) { stage }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .safeAreaBar(edge: .bottom) { AddProjectActionBar().padding(.top, 12) }
            }
        }
        .padding(.horizontal, 30).padding(.top, 34).padding(.bottom, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .environment(ui)
        .animation(Motion.a(Motion.morph, still), value: model.projectDraft?.locked)
        .animation(Motion.a(Motion.move, still), value: model.projectDraft == nil)
    }

    @ViewBuilder private var stage: some View {
        if let d = model.projectDraft {
            if d.locked {
                SetupStage(draft: d, lock: lock).transition(.opacity)
            } else {
                InterviewSheetStage(draft: d, lock: lock).transition(.opacity)
            }
        } else {
            AddProjectStart().transition(.opacity)
        }
    }

    /// The way out and the track, each its own glass capsule, side by side (never glass on glass).
    private var header: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 14) {
                Button { model.addingProject = false } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(IconButton(size: 32))
                .keyboardShortcut(.cancelAction)
                .help(model.projectDraft == nil ? String(localized: "Close (Esc)", table: "AddProject", bundle: .cherry) : String(localized: "Close (Esc). The draft is kept; Add project… opens it again.", table: "AddProject", bundle: .cherry))
                .accessibilityLabel(model.projectDraft == nil ? String(localized: "Close", table: "AddProject", bundle: .cherry) : String(localized: "Close and keep the draft", table: "AddProject", bundle: .cherry))
                .padding(4)
                .surfaceCapsule()
                AddStageTrack(current: model.addStage, ns: track)
                    .padding(4)
                    .surfaceCapsule()
            }
        }
    }

    private var title: String {
        guard let name = model.projectDraft?.sheet?.name, !name.isEmpty else { return String(localized: "Add project", table: "AddProject", bundle: .cherry) }
        return name
    }

    /// What the last step could not do, with Try again.
    @ViewBuilder private var problem: some View {
        if let text = model.projectProblem {
            HStack(spacing: 10) {
                Text(text).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if model.canRetryProjectStep {
                    PaneButton(String(localized: "Try again", table: "AddProject", bundle: .cherry), disabled: model.projectBusy != nil) {
                        guard model.projectBusy == nil else { return }
                        model.retryProjectStep()
                    }
                }
            }
        }
    }

    /// "Add project", or the sheet's name, and what Add project… is doing now with the working indicator.
    private var eyebrow: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if let busy = model.projectBusy {
                Working()
                Text(busy).font(.system(size: 13)).foregroundStyle(.secondary)
            }
        }
        .animation(Motion.a(Motion.snap, still), value: model.projectBusy)
    }
}

/// Folders → Interview → Sheet → Setup, the current one on a light cherry fill (not glass) that slides between them.
private struct AddStageTrack: View {
    let current: AddStage
    let ns: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        HStack(spacing: 4) {
            ForEach(AddStage.allCases, id: \.self) { s in
                if s.rawValue > 0 {
                    Rectangle().fill(Color.white.opacity(s.rawValue <= current.rawValue ? 0.6 : 0.2)).frame(width: 14, height: 1.5).accessibilityHidden(true)
                }
                step(s)
            }
        }
        .animation(Motion.a(Motion.morph, still), value: current)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Step", tableName: "AddProject", bundle: .cherry))
    }

    private func step(_ s: AddStage) -> some View {
        let on = s == current
        return Text(s.title).font(.system(size: 13, weight: on ? .semibold : .regular))
            .foregroundStyle(on ? Color.white : s.rawValue < current.rawValue ? Color.primary : Color.secondary)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background { if on { marker } }
            .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private var marker: some View {
        let pill = Capsule().fill(Color.cherry.opacity(0.55))
        if still { pill.transition(.opacity) } else { pill.matchedGeometryEffect(id: "now", in: ns) }
    }
}

// MARK: - Start

/// A name and the folders. The name is suggested from the first folder; an existing name is upgraded in place.
private struct AddProjectStart: View {
    @Environment(AppModel.self) private var model
    @FocusState private var naming: Bool

    /// The start form lives in the model, so closing the window keeps it.
    private var name: Binding<String> {
        Binding(get: { model.projectStartForm.name }, set: { model.projectStartForm.name = $0 })
    }
    private var folderList: [URL] { model.projectStartForm.folders }
    private var existing: Bool {
        let n = model.projectStartForm.name.trimmingCharacters(in: .whitespaces)
        return !n.isEmpty && model.knownProjects.contains { $0.caseInsensitiveCompare(n) == .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pick the project's folders. Cherry Flow reads what they already say, asks you only the rest, and shows a sheet you lock before anything is set up.", tableName: "AddProject", bundle: .cherry)
                .font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.sample {
                Text("Sample board: nothing is set up for real.", tableName: "AddProject", bundle: .cherry).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.amber)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Project name", tableName: "AddProject", bundle: .cherry).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                TextField(String(localized: "Project name", table: "AddProject", bundle: .cherry), text: name)
                    .textFieldStyle(.plain).font(.system(size: 15))
                    .padding(.horizontal, 14).frame(height: 38)
                    .background(Color.black.opacity(0.45), in: .rect(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(naming ? 0.5 : 0.3)) }
                    .focused($naming)
                    .frame(maxWidth: 360)
                    .accessibilityLabel(Text("Project name", tableName: "AddProject", bundle: .cherry))
                if existing {
                    Text("\(model.projectStartForm.name) is already a project: what it has is kept, only what is missing is added.", tableName: "AddProject", bundle: .cherry)
                        .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            folders
        }
        .padding(24)
        .frame(maxWidth: 720, alignment: .leading)
        .contentPanel(26)
        .onAppear { naming = true }
    }

    private var folders: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Folders", tableName: "AddProject", bundle: .cherry).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                PaneButton(String(localized: "Choose folders…", table: "AddProject", bundle: .cherry)) { pick() }
                    .help(String(localized: "One folder, a folder holding several repos, or one folder per repo", table: "AddProject", bundle: .cherry))
                    .accessibilityLabel(Text("Choose folders", tableName: "AddProject", bundle: .cherry))
            }
            if folderList.isEmpty {
                Text("No folder yet.", tableName: "AddProject", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            ForEach(folderList, id: \.self) { url in
                HStack(spacing: 8) {
                    Image(systemName: "folder").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(shortFolder(url.path)).font(.system(size: 14)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button { remove(url) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 24, height: 24) }
                        .buttonStyle(IconButton(size: 24))
                        .foregroundStyle(.secondary)
                        .help(String(localized: "Remove \(url.lastPathComponent)", table: "AddProject", bundle: .cherry))
                        .accessibilityLabel(Text("Remove \(url.lastPathComponent)", tableName: "AddProject", bundle: .cherry))
                }
                .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 4)
                .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 10))
            }
        }
    }

    private func pick() {
        let picked = chooseProjectFolders()
        guard !picked.isEmpty else { return }
        let before = folderList
        setFolders(before + picked.filter { !before.contains($0) })
    }

    private func remove(_ url: URL) { setFolders(folderList.filter { $0 != url }) }

    /// A new first folder renames the project only when he kept the old suggestion (or typed nothing).
    private func setFolders(_ folders: [URL]) {
        let old = suggestedProjectName(folderList), typed = model.projectStartForm.name
        model.projectStartForm.folders = folders
        if typed.trimmingCharacters(in: .whitespaces).isEmpty || typed == old { model.projectStartForm.name = suggestedProjectName(folders) }
    }
}

// MARK: - Detection, interview and the sheet

/// What the folders say and the interviewer's question on the left, the sheet taking shape on the right.
private struct InterviewSheetStage: View {
    let draft: ProjectDraft
    let lock: Namespace.ID
    @Environment(AppModel.self) private var model
    @Environment(AddProjectUI.self) private var ui

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    InterviewCard(draft: draft)
                    if !draft.detected.isEmpty {
                        DetectionPanel(detected: draft.detected, existing: draft.sheet?.existing ?? ExistingProject())
                    }
                    if let sheet = draft.sheet { ExistingPanel(sheet: sheet) }
                }
                .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if let sheet = model.editableSheet {
                SheetPanel(sheet: sheet, problems: ui.problems, detected: draft.detected, detectedGitHub: detectedGitHub, lock: lock)
                    .frame(width: 440)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .onChange(of: draft.sheet) { _, _ in if !ui.problems.isEmpty { ui.problems = []; ui.showProblems = false } } // they were about the sheet before
    }

    /// Folder → the GitHub owner/name detection found. A repo in here keeps it; only the others can name and create one.
    private var detectedGitHub: [String: String] {
        var map: [String: String] = [:]
        for r in detectedRows(draft.detected) { if let gh = r.github { map[r.folder] = gh } }
        return map
    }
}

/// The question, why it matters, the suggested answers (the first recommended) and his own words. Or what the interviewer is doing.
private struct InterviewCard: View {
    let draft: ProjectDraft
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        Group {
            if let q = model.projectQuestion {
                ProjectQuestionContent(question: q, number: draft.answers.count + 1).id("\(draft.answers.count)-\(q.question)")
                    .transition(still ? AnyTransition.opacity : AnyTransition.asymmetric(insertion: AnyTransition.offset(x: 40).combined(with: .opacity), removal: AnyTransition.offset(x: -56).combined(with: .opacity)))
            } else {
                waiting
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface(26)
        .animation(Motion.a(Motion.move, still), value: model.projectQuestion?.question)
    }

    @ViewBuilder private var waiting: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let busy = model.projectBusy {
                HStack(spacing: 10) {
                    Working()
                    Text(busy).font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                }
                Text(draft.sheet == nil ? String(localized: "Cherry Flow reads the folders, then drafts the sheet.", table: "AddProject", bundle: .cherry) : String(localized: "The sheet already holds what the folders say. A fuller draft of the purpose, risks and rules replaces anything you haven't changed.", table: "AddProject", bundle: .cherry))
                    .font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if draft.sheet != nil {
                Text("Drafted: check it", tableName: "AddProject", bundle: .cherry).font(.system(size: 26, weight: .semibold)).tracking(-0.4).accessibilityAddTraits(.isHeader)
                Text("The purpose, risks and rules on the right are a draft from the folders. Change what's wrong, confirm the Check notes, then lock. Nothing runs before you press Run.", tableName: "AddProject", bundle: .cherry)
                    .font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("The folders have not been read yet.", tableName: "AddProject", bundle: .cherry).font(.system(size: 15)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Like New Feature's question: the recommendation first with a hairline and a word, the rest as equals, then his own answer.
private struct ProjectQuestionContent: View {
    let question: ProjectQuestion
    let number: Int
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var decided: String?
    @State private var typed = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Question \(number)", tableName: "AddProject", bundle: .cherry).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).monospacedDigit()
                Text(question.question).font(.system(size: 26, weight: .semibold)).tracking(-0.4)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                if !question.why.isEmpty {
                    Text(question.why).font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 4)
            ForEach(Array(question.options.prefix(4).enumerated()), id: \.offset) { i, o in option(o, index: i) }
            ownAnswer
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { AccessibilityNotification.Announcement(question.question).post() }
        // The answer did not go through (the same question is still here once the work stops): he can pick again.
        .onChange(of: model.projectBusy) { _, busy in if busy == nil, decided != nil { decided = nil } }
    }

    private func option(_ text: String, index i: Int) -> some View {
        let recommended = i == 0, on = decided == text
        return Button { answer(text) } label: {
            HStack(alignment: .top, spacing: 12) {
                Text("\(i + 1)").font(.system(size: 13, weight: .semibold)).monospacedDigit()
                    .frame(width: 24, height: 24).background(Color.white.opacity(0.14), in: .rect(cornerRadius: 6))
                    .accessibilityHidden(true)
                Text(text).font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if recommended { Text("Recommended", tableName: "AddProject", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 2) }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(on ? 0.16 : 0.06), in: .rect(cornerRadius: 16))
            .overlay {
                if recommended || on { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(on ? 0.4 : 0.22), lineWidth: 1) }
            }
        }
        .buttonStyle(SoftButton(radius: 16))
        .opacity(decided != nil && !on ? 0.35 : 1)
        .disabled(decided != nil)
        .accessibilityLabel(text)
        .accessibilityHint(recommended ? String(localized: "Recommended", table: "AddProject", bundle: .cherry) : "")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// "Something else…": his own words; Return sends them.
    private var ownAnswer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "text.cursor").font(.system(size: 13, weight: .semibold)).frame(width: 24).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(question.options.isEmpty ? String(localized: "Your answer…", table: "AddProject", bundle: .cherry) : String(localized: "Something else…", table: "AddProject", bundle: .cherry), text: $typed, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .semibold))
                .focused($typing)
                .onSubmit { answer(typed) }
                .disabled(decided != nil)
                .accessibilityLabel(Text("Your own answer. Return sends it.", tableName: "AddProject", bundle: .cherry))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(typing ? 0.16 : 0.06), in: .rect(cornerRadius: 16))
        .overlay { if typing { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.4), lineWidth: 1) } }
        .opacity(decided != nil && decided != typed ? 0.35 : 1)
    }

    private func answer(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, decided == nil, model.projectBusy == nil else { return }
        withAnimation(Motion.a(Motion.snap, still)) { decided = t }
        withAnimation(Motion.a(Motion.move, still)) { model.answerProjectQuestion(t) }
    }
}

/// Per repo, what detection found. Content: a solid panel.
private struct DetectionPanel: View {
    let detected: [DetectedRepo]
    let existing: ExistingProject

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("What the folders say", tableName: "AddProject", bundle: .cherry).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            ForEach(detectedRows(detected), id: \.folder) { r in DetectedRow(repo: r, t3: existing.t3Projects[r.folder] ?? existing.t3Projects[t3Folder(for: r.folder, detected: detected)]) }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentPanel(22)
    }
}

private struct DetectedRow: View {
    let repo: DetectedRepo
    let t3: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(.secondary).accessibilityHidden(true)
                Text((repo.folder as NSString).lastPathComponent).font(.system(size: 15, weight: .semibold))
                Text(shortFolder(repo.folder)).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if !repo.stack.isEmpty && (repo.isGit || repo.children.isEmpty) {
                FlowLayout(spacing: 6) {
                    ForEach(repo.stack, id: \.self) { s in
                        Text(s).font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.white.opacity(0.10), in: .capsule)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text("Stack: \(repo.stack.joined(separator: ", "))", tableName: "AddProject", bundle: .cherry))
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                ForEach(detectionFacts(repo, t3Project: t3), id: \.label) { f in
                    GridRow {
                        Text(f.label).font(.system(size: 13)).foregroundStyle(.secondary)
                            .accessibilityHidden(true) // the value cell says it
                        Text(f.value).font(.system(size: 13)).foregroundStyle(f.warn ? Color.amber : Color.primary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            .accessibilityLabel(Text(verbatim: "\(f.label): \(f.value)"))
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.panelRaised, in: .rect(cornerRadius: 14))
    }
}

/// Upgrade in place: what the name already has beside what locking adds.
private struct ExistingPanel: View {
    let sheet: ProjectSheet
    @Environment(AppModel.self) private var model

    var body: some View {
        let there = alreadyThere(sheet)
        HStack(alignment: .top, spacing: 20) {
            group(String(localized: "Already there", table: "AddProject", bundle: .cherry), there.isEmpty ? [String(localized: "Nothing yet: \(sheet.name) is new.", table: "AddProject", bundle: .cherry)] : there, icon: "checkmark.circle")
            group(String(localized: "Will be added", table: "AddProject", bundle: .cherry), willBeAdded(sheet, detected: model.projectDraft?.detected ?? []), icon: "plus.circle")
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentPanel(22)
    }

    private func group(_ title: String, _ lines: [String], icon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            ForEach(lines, id: \.self) { l in
                Label { Text(l).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true) } icon: {
                    Image(systemName: icon).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

/// The sheet he locks: every field editable except what Start and detection settled (the name, the business, a detected GitHub repo). A sheet of glass that seals into the strip above the checklist on the lock.
private struct SheetPanel: View {
    @Environment(AppModel.self) private var model
    @Binding var sheet: ProjectSheet
    let problems: [String]
    let detected: [DetectedRepo]
    let detectedGitHub: [String: String]
    let lock: Namespace.ID

    /// Never block locking: uncommitted changes, plan limits, and drafted rules that would loosen a safety rule.
    /// The interviewer's Check notes keep their English "Check: " mark in the model; the label is shown in his language.
    private var notes: [String] {
        model.projectWarnings.filter { $0.hasPrefix("Check: ") }.map { note in
            let text = String(note.dropFirst("Check: ".count))
            return String(localized: "Check: \(text)", table: "AddProject", bundle: .cherry)
        } +
        sheetNotes(sheet, detected: detected, waiting: waitingBuildable(model.snapshot.tasks, sheet: sheet)) + sheet.repos.flatMap { r in
            ruleWarnings(r.repoRules + "\n" + r.verifierRules).map { "\(r.github): \($0)" }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.open").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("The sheet", tableName: "AddProject", bundle: .cherry).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                }
                if !problems.isEmpty { problemList }
                if !notes.isEmpty { noteList }
                ProjectFields(sheet: $sheet)
                ForEach($sheet.repos, id: \.folder) { $repo in RepoFields(repo: $repo, detected: detectedGitHub[repo.folder]) }
                StageFields(sheet: $sheet)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 22))
        .surface(22, id: "sheet", in: lock, morph: true)
    }

    private var noteList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(notes, id: \.self) { n in
                Label(n, systemImage: "info.circle").font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Notes", tableName: "AddProject", bundle: .cherry))
    }

    private var problemList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(problems, id: \.self) { p in
                Label(p, systemImage: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(Color.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Fix these before locking", tableName: "AddProject", bundle: .cherry))
    }
}

/// A labelled text field on the sheet: a dark inset, one line or several.
private struct SheetField: View {
    let title: String
    @Binding var text: String
    var prompt = ""
    var lines = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            TextField(prompt.isEmpty ? title : prompt, text: $text, axis: .vertical)
                .lineLimit(lines == 1 ? 1...1 : lines...12)
                .textFieldStyle(.plain).font(.system(size: 14))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.black.opacity(0.45), in: .rect(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.3)) }
                .accessibilityLabel(title)
        }
    }
}

/// A value the sheet shows but does not change.
private struct SheetValue: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            Text(value.isEmpty ? "—" : value).font(.system(size: 14)).textSelection(.enabled)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(title): \(value)"))
    }
}

/// An optional text as a field: empty is nil.
private func orEmpty(_ b: Binding<String?>) -> Binding<String> {
    Binding(get: { b.wrappedValue ?? "" }, set: { b.wrappedValue = $0.isEmpty ? nil : $0 })
}

private struct ProjectFields: View {
    @Binding var sheet: ProjectSheet
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Settled at Start: a new name means a new Add project….
            SheetValue(title: String(localized: "Name", table: "AddProject", bundle: .cherry), value: sheet.name)
            SheetValue(title: String(localized: "Dispatcher business", table: "AddProject", bundle: .cherry), value: sheet.business)
            Stepper(String(localized: "Cards at once (WIP): \(sheet.wip)", table: "AddProject", bundle: .cherry), value: $sheet.wip, in: 1...5)
                .font(.system(size: 14))
                .accessibilityLabel(Text("Cards at once, WIP", tableName: "AddProject", bundle: .cherry))
                .accessibilityValue(Text(sheet.wip, format: .number))
            SheetField(title: String(localized: "Purpose", table: "AddProject", bundle: .cherry), text: $sheet.purpose, prompt: String(localized: "What the project is for, in a short paragraph", table: "AddProject", bundle: .cherry), lines: 2)
            SheetField(title: String(localized: "Risk", table: "AddProject", bundle: .cherry), text: $sheet.risk, prompt: String(localized: "What can go wrong, in your words", table: "AddProject", bundle: .cherry), lines: 2)
            SheetField(title: String(localized: "Owner on GitHub", table: "AddProject", bundle: .cherry), text: orEmpty($sheet.vaultOwner), prompt: String(localized: "owner of the vault repo and new repos", table: "AddProject", bundle: .cherry))
        }
    }
}

/// One repo of the sheet.
private struct RepoFields: View {
    @Binding var repo: SheetRepo
    /// The owner/name detection found; nil when the folder has no GitHub remote, the only case where he names and creates one.
    let detected: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(shortFolder(repo.folder)).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            }
            if let detected {
                SheetValue(title: String(localized: "GitHub repo", table: "AddProject", bundle: .cherry), value: detected)
            } else {
                SheetField(title: String(localized: "GitHub repo", table: "AddProject", bundle: .cherry), text: $repo.github, prompt: String(localized: "owner/name", table: "AddProject", bundle: .cherry))
                Toggle(String(localized: "Create it on GitHub, private", table: "AddProject", bundle: .cherry), isOn: $repo.createRemote)
                    .font(.system(size: 14))
                    .help(String(localized: "Asks once more before creating it, and again before the first push", table: "AddProject", bundle: .cherry))
            }
            SheetField(title: String(localized: "Base branch", table: "AddProject", bundle: .cherry), text: $repo.baseBranch, prompt: "main")
            Toggle(String(localized: "Require CI before merging", table: "AddProject", bundle: .cherry), isOn: $repo.requireCi).font(.system(size: 14))
            if repo.needsRequiredCheck {
                Text("No required check on GitHub: a card in To Do asks for one.", tableName: "AddProject", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SheetField(title: String(localized: "Rules for the builder", table: "AddProject", bundle: .cherry), text: $repo.repoRules, prompt: String(localized: "What agents must do or never do here", table: "AddProject", bundle: .cherry), lines: 3)
            SheetField(title: String(localized: "Rules for the verifier", table: "AddProject", bundle: .cherry), text: $repo.verifierRules, prompt: String(localized: "What the verifier checks besides the cards", table: "AddProject", bundle: .cherry), lines: 3)
        }
        .padding(14)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Repo \(repo.github.isEmpty ? shortFolder(repo.folder) : repo.github)", tableName: "AddProject", bundle: .cherry))
    }
}

private struct StageFields: View {
    @Binding var sheet: ProjectSheet
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Stages", tableName: "AddProject", bundle: .cherry).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                ForEach(StageKind.allCases, id: \.self) { k in
                    Toggle(k.rawValue, isOn: stage(k)).font(.system(size: 14)).accessibilityLabel(Text("Stage \(k.rawValue)", tableName: "AddProject", bundle: .cherry))
                }
            }
            SheetField(title: String(localized: "Dev name", table: "AddProject", bundle: .cherry), text: orEmpty($sheet.devName), prompt: "staging")
            SheetField(title: String(localized: "Dev URL", table: "AddProject", bundle: .cherry), text: orEmpty($sheet.devURL))
            SheetField(title: String(localized: "Prod name", table: "AddProject", bundle: .cherry), text: orEmpty($sheet.prodName), prompt: "production")
            SheetField(title: String(localized: "Prod URL", table: "AddProject", bundle: .cherry), text: orEmpty($sheet.prodURL))
        }
    }

    private func stage(_ k: StageKind) -> Binding<Bool> {
        Binding(get: { sheet.stages.contains(k) }, set: { on in
            if on { sheet.stages.insert(k) } else { sheet.stages.remove(k) }
        })
    }
}

// MARK: - Setup checklist

/// The locked sheet pinned on top as one line, then the setup steps.
private struct SetupStage: View {
    let draft: ProjectDraft
    let lock: Namespace.ID

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PinnedSheet(sheet: draft.sheet, finished: setupFinished(draft.steps), lock: lock)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Setup", tableName: "AddProject", bundle: .cherry).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader).padding(.bottom, 6)
                    if draft.steps.isEmpty {
                        Text("Nothing to set up: everything is already there.", tableName: "AddProject", bundle: .cherry).font(.system(size: 14)).foregroundStyle(.secondary)
                    }
                    ForEach(draft.steps) { SetupRow(step: $0, sheet: draft.sheet) }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: 900)
            .contentPanel(22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The sheet as one line on glass, after the panel sealed into it.
private struct PinnedSheet: View {
    let sheet: ProjectSheet?
    let finished: Bool
    let lock: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var sealed = false

    var body: some View {
        let repos = sheet?.repos.map { $0.github.isEmpty ? shortFolder($0.folder) : $0.github } ?? []
        HStack(spacing: 10) {
            Image(systemName: !sealed ? "lock.open" : finished ? "checkmark.seal.fill" : "lock.fill")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(.secondary)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityLabel(!sealed ? String(localized: "Locking", table: "AddProject", bundle: .cherry) : finished ? String(localized: "Set up", table: "AddProject", bundle: .cherry) : String(localized: "Locked", table: "AddProject", bundle: .cherry))
            Text(sheet?.name ?? "").font(.system(size: 15, weight: .semibold)).lineLimit(1).layoutPriority(1)
            Text(repos.joined(separator: ", ")).font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            if let s = sheet {
                Text("\(s.business) · WIP \(s.wip) · \(sheetStagesText(s.stages))", tableName: "AddProject", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize()
            }
        }
        .padding(.horizontal, 18).frame(height: 46)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface(23, id: "sheet", in: lock, morph: true)
        .accessibilityElement(children: .combine)
        .task {
            try? await Task.sleep(for: .milliseconds(still ? 0 : 300)) // while the panel seals into the strip
            withAnimation(Motion.a(Motion.snap, still)) { sealed = true }
        }
    }
}

/// One step: its state, the exact action, and Approve or Retry where it needs him.
private struct SetupRow: View {
    let step: SetupStep
    let sheet: ProjectSheet?
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon.frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(setupStepTitle(step.kind, sheet: sheet)).font(.system(size: 15, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                if let line { Text(line).font(.system(size: 13)).foregroundStyle(lineColor).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            }
            Spacer(minLength: 12)
            action
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(step.state == .needsApproval ? Color.white.opacity(0.06) : Color.clear, in: .rect(cornerRadius: 12))
        .animation(Motion.a(Motion.snap, still), value: step.state)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var icon: some View {
        switch step.state {
        case .waiting: Image(systemName: "circle").foregroundStyle(.secondary).accessibilityLabel(Text("Waiting", tableName: "AddProject", bundle: .cherry))
        case .needsApproval: Image(systemName: "hand.raised.fill").foregroundStyle(Color.amber).accessibilityLabel(Text("Needs your approval", tableName: "AddProject", bundle: .cherry))
        case .running: Working()
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.primary).accessibilityLabel(Text("Done", tableName: "AddProject", bundle: .cherry))
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Color.amber).accessibilityLabel(Text("Failed", tableName: "AddProject", bundle: .cherry))
        case .skipped: Image(systemName: "arrow.uturn.forward.circle").foregroundStyle(.secondary).accessibilityLabel(Text("Skipped", tableName: "AddProject", bundle: .cherry))
        }
    }

    private var line: String? {
        switch step.state {
        case .waiting, .running: nil
        case .needsApproval: setupApprovalNote(step.kind)
        case .done(let s), .failed(let s): s.isEmpty ? nil : s
        case .skipped(let s): s.isEmpty ? String(localized: "Skipped", table: "AddProject", bundle: .cherry) : String(localized: "Skipped: \(s)", table: "AddProject", bundle: .cherry)
        }
    }

    private var lineColor: Color {
        if case .failed = step.state { return Color.amber }
        return Color.secondary
    }

    @ViewBuilder private var action: some View {
        switch step.state {
        case .needsApproval:
            Button {
                guard model.projectBusy == nil else { return }
                Task { await model.approveSetupStep(step.id) }
            } label: {
                Text(setupApproveTitle(step.kind)).font(.system(size: 14, weight: .semibold)).padding(.horizontal, 16).frame(height: 30)
            }
            .buttonStyle(SolidCherry()) // a solid fill: the checklist is content, not glass
            .disabled(model.projectBusy != nil)
            .help(setupStepTitle(step.kind, sheet: sheet))
            .accessibilityLabel(setupApproveTitle(step.kind))
        case .failed:
            PaneButton(String(localized: "Retry", table: "AddProject", bundle: .cherry), disabled: model.projectBusy != nil) {
                guard model.projectBusy == nil else { return }
                Task { await model.retrySetupStep(step.id) }
            }
                .accessibilityLabel(Text("Retry: \(setupStepTitle(step.kind, sheet: sheet))", tableName: "AddProject", bundle: .cherry))
        default:
            EmptyView()
        }
    }
}

// MARK: - The action bar

/// Like New Feature's: the secondary action leading, the primary trailing with ⌘↩, each its own glass button, never on a glass bar.
/// A disabled primary says what is missing in plain text between them.
private struct AddProjectActionBar: View {
    @Environment(AppModel.self) private var model
    @Environment(AddProjectUI.self) private var ui
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        HStack(spacing: 12) {
            if let d = model.projectDraft {
                if d.locked { setupBar(d) } else { sheetBar(d) }
            } else {
                startBar
            }
        }
        .font(.system(size: 13))
        .frame(minHeight: 44)
        .frame(maxWidth: 1000)
        .frame(maxWidth: .infinity)
    }

    private func missing(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
    }

    private func primary(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text("⌘↩").font(.system(size: 13, weight: .medium)).opacity(0.75).accessibilityHidden(true)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
        }
        .buttonStyle(.glassProminent).tint(Color.cherry).controlSize(.large)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!enabled)
        .accessibilityLabel(title)
    }

    // MARK: Start

    @ViewBuilder private var startBar: some View {
        let form = model.projectStartForm
        let named = !form.name.trimmingCharacters(in: .whitespaces).isEmpty
        let ready = named && !form.folders.isEmpty && model.projectBusy == nil
        Spacer(minLength: 12)
        if form.folders.isEmpty { missing(String(localized: "Choose a folder first", table: "AddProject", bundle: .cherry)) } else if !named { missing(String(localized: "Name the project first", table: "AddProject", bundle: .cherry)) }
        primary(String(localized: "Start", table: "AddProject", bundle: .cherry), enabled: ready) {
            guard model.projectBusy == nil else { return }
            let name = model.projectStartForm.name.trimmingCharacters(in: .whitespaces), folders = model.projectStartForm.folders
            Task { await model.startAddProject(name: name, folders: folders) }
        }
        .help(String(localized: "Reads the folders and drafts the sheet for you to check (⌘↩)", table: "AddProject", bundle: .cherry))
    }

    // MARK: Interview and sheet

    @ViewBuilder private func sheetBar(_ d: ProjectDraft) -> some View {
        cancelButton(d)
        Spacer(minLength: 12)
        if !ui.problems.isEmpty {
            Button { ui.showProblems.toggle() } label: {
                Label(addProjectCounted(ui.problems.count) { String(localized: "\(ui.problems.count) things to fix", table: "AddProject", bundle: .cherry, locale: $0) }, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.amber)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Show what stops the lock", table: "AddProject", bundle: .cherry))
            .popover(isPresented: Bindable(ui).showProblems, arrowEdge: .top) { ProblemsPopover(problems: ui.problems).keepsOpenAcrossApps() }
        } else if d.sheet == nil {
            missing(String(localized: "The sheet comes once the folders are read", table: "AddProject", bundle: .cherry))
        } else if model.projectQuestion != nil {
            missing(String(localized: "You can lock now; open lines keep their defaults", table: "AddProject", bundle: .cherry))
        }
        primary(String(localized: "Lock the sheet", table: "AddProject", bundle: .cherry), enabled: d.sheet != nil && model.projectBusy == nil) { lockSheet() }
            .help(String(localized: "Locks the sheet and plans the setup. Nothing runs before you press Run (⌘↩).", table: "AddProject", bundle: .cherry))
    }

    private func lockSheet() {
        guard let sheet = model.projectDraft?.sheet else { return }
        withAnimation(Motion.a(Motion.morph, still)) { ui.problems = model.lockProjectSheet(sheet) }
        ui.showProblems = !ui.problems.isEmpty // shown where he is, not at the top of the sheet he has scrolled past
        if !ui.problems.isEmpty {
            AccessibilityNotification.Announcement(addProjectCounted(ui.problems.count) { String(localized: "\(ui.problems.count) problems to fix before locking", table: "AddProject", bundle: .cherry, locale: $0) }).post()
        }
    }

    // MARK: Setup

    @ViewBuilder private func setupBar(_ d: ProjectDraft) -> some View {
        if setupFinished(d.steps) {
            Spacer(minLength: 12)
            primary(String(localized: "Done", table: "AddProject", bundle: .cherry), enabled: model.projectBusy == nil) {
                guard model.projectBusy == nil else { return }
                model.finishAddProject()
                model.addingProject = false
            }
            .help(d.sheet.map { String(localized: "Closes Add project…. New Feature… can plan for \($0.name) now.", table: "AddProject", bundle: .cherry) } ?? String(localized: "Closes Add project…. New Feature… can plan for the project now.", table: "AddProject", bundle: .cherry))
        } else {
            cancelButton(d)
            missing(String(localized: "If you cancel, finished steps stay done.", table: "AddProject", bundle: .cherry))
            Spacer(minLength: 12)
            if model.projectBusy != nil {
                missing(String(localized: "Wait for the running step", table: "AddProject", bundle: .cherry))
            } else if setupNeedsApproval(d.steps) {
                missing(String(localized: "A step above waits for your approval", table: "AddProject", bundle: .cherry))
            }
            primary(String(localized: "Run", table: "AddProject", bundle: .cherry), enabled: model.projectBusy == nil && setupHasWaiting(d.steps)) {
                guard model.projectBusy == nil else { return }
                Task { await model.runProjectSetup() }
            }
                .help(String(localized: "Runs every waiting step it may run without asking; stops at one that needs your approval (⌘↩).", table: "AddProject", bundle: .cherry))
        }
    }

    // MARK: Cancel

    private func cancelButton(_ d: ProjectDraft) -> some View {
        @Bindable var ui = ui
        let title = d.sheet.map { String(localized: "Stop adding \($0.name)?", table: "AddProject", bundle: .cherry) } ?? String(localized: "Stop adding this project?", table: "AddProject", bundle: .cherry)
        return Button(String(localized: "Cancel…", table: "AddProject", bundle: .cherry)) { ui.askCancel = true }
            .buttonStyle(.glass).controlSize(.large)
            .disabled(model.projectBusy != nil)
            .help(model.projectBusy != nil ? String(localized: "Wait for the running step", table: "AddProject", bundle: .cherry) : String(localized: "Drops this Add project… draft. Steps already finished stay done.", table: "AddProject", bundle: .cherry))
            .confirmationDialog(title, isPresented: $ui.askCancel) {
                Button(String(localized: "Stop adding", table: "AddProject", bundle: .cherry), role: .destructive) {
                    guard model.projectBusy == nil else { return }
                    model.cancelAddProject()
                    model.addingProject = false
                }
                Button(String(localized: "Keep going", table: "AddProject", bundle: .cherry), role: .cancel) {}
            } message: {
                Text("Steps already finished stay done: nothing is undone. The answers and the sheet are dropped.", tableName: "AddProject", bundle: .cherry)
            }
    }
}


/// What stops the lock, beside the Lock button: each problem in his words.
private struct ProblemsPopover: View {
    let problems: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Before locking", tableName: "AddProject", bundle: .cherry).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            ForEach(problems, id: \.self) { p in
                Label(p, systemImage: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(Color.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 360, alignment: .leading)
    }
}
