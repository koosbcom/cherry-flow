import CherryCore
import SwiftUI
import UniformTypeIdentifiers

/// The window toolbar's one prominent action, on every screen (UI2 §1). ⌘N does the same from the File menu.
struct NewFeatureButton: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Button("New Feature…", systemImage: "sparkles") { model.openFeatureFlow() }
            .labelStyle(.titleAndIcon)
            .buttonStyle(.glassProminent)
            .tint(Color.cherry)
            .help("Describe a feature, answer a few questions, get every card and an estimate (⌘N)")
    }
}

/// Beside it, the drafts in progress. Shown only when there are some.
struct FeatureDraftsMenu: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let drafts = model.featureDrafts.active
        Menu(drafts.count == 1 ? "1 draft" : "\(drafts.count) drafts") {
            ForEach(drafts) { d in Button(featureTitle(d)) { model.openFeatureFlow(d.id) } }
        }
        .fixedSize()
    }
}

/// The draft touched last, for "Continue …".
func latestDraft(_ drafts: FeatureDrafts) -> FeatureDraft? { drafts.active.max { $0.touchedAt < $1.touchedAt } }

/// How a draft is named in menus: its feature once the interviewer proposed one, else the start of the description.
func featureTitle(_ d: FeatureDraft) -> String {
    d.deliverable.feature.isEmpty ? "\(d.project): \(d.description.prefix(50))" : "\(d.project): \(d.deliverable.feature)"
}

/// One line of the deliverable panel in words. Empty while it is open.
func deliverableLine(_ d: DeliverableDraft, _ field: DeliverableField) -> String {
    switch field {
    case .name: d.name
    case .promise: d.promise
    case .scenarios: d.scenarios.map { "\($0.id)  \($0.text)" }.joined(separator: "\n")
    case .runsIn:
        switch d.runsIn {
        case .production: "Production"
        case .test(let env): "Test: \(env)"
        case nil: ""
        }
    case .outOfScope: d.outOfScope.joined(separator: "\n")
    case .steps: d.steps
    case .link: d.link
    }
}

func fieldName(_ field: DeliverableField) -> String {
    switch field {
    case .name: "Name"
    case .promise: "Promise"
    case .scenarios: "Scenarios"
    case .runsIn: "Runs in"
    case .outOfScope: "Out of scope"
    case .steps: "Steps to try it"
    case .link: "Link"
    }
}

/// A secondary button on a content panel: a plain fill, not glass.
struct PaneButton: View {
    let title: String
    var disabled = false
    let action: () -> Void
    init(_ title: String, disabled: Bool = false, action: @escaping () -> Void) { self.title = title; self.disabled = disabled; self.action = action }
    var body: some View {
        Button(action: action) { Text(title).fontWeight(.medium).padding(.horizontal, 14).padding(.vertical, 7) }
            .buttonStyle(SoftButton(radius: 10, base: 0.14))
            .disabled(disabled)
            .opacity(disabled ? 0.4 : 1)
    }
}

/// Runs `body` with read access to files picked in an open panel.
func withAccess(_ urls: [URL], _ body: ([URL]) -> Void) {
    let opened = urls.map { $0.startAccessingSecurityScopedResource() }
    body(urls)
    for (url, open) in zip(urls, opened) where open { url.stopAccessingSecurityScopedResource() }
}

/// The paperclip: picks documents for the helpers, several at once, of any type.
struct AttachButton: View {
    let attach: ([URL]) -> Void
    @State private var importing = false
    var body: some View {
        Button("Attach…", systemImage: "paperclip") { importing = true }
            .buttonStyle(.glass)
            .help("Attach documents for the helpers to read: PDF, images, text, Word and more, up to 25 MB each")
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { withAccess(urls, attach) }
            }
    }
}

/// One attached file: its name and size, and a ✕ that takes it off. A plain fill, not glass (it is content).
struct FileChip: View {
    let file: FeatureFile
    var unread = false
    let remove: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: unread ? "exclamationmark.triangle.fill" : "doc").font(.system(size: 12)).foregroundStyle(unread ? Color.amber : Color.soft).accessibilityHidden(true)
            Text(file.name).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle).help(file.name)
            Text(fileSize(file.bytes)).font(.system(size: 12)).monospacedDigit().foregroundStyle(Color.soft).fixedSize()
            Spacer(minLength: 0)
            Button(action: remove) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 18, height: 18) }
                .buttonStyle(.plain).foregroundStyle(Color.soft)
                .help("Remove \(file.name). No helper is given it from now on.")
                .accessibilityLabel("Remove \(file.name)")
        }
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 6)
        .background(Color.white.opacity(0.08), in: .capsule)
        .accessibilityElement(children: .contain)
    }
}

/// "Files" in the deliverable panel and the review's side pane: the chips, the paperclip, why a file was not attached,
/// and the files a helper could not open, with Try again.
struct FeatureFilesBox: View {
    let draft: FeatureDraft
    @Environment(AppModel.self) private var model

    var body: some View {
        let unread = Set(model.featureUnread[draft.id] ?? [])
        let unreadNames = draft.files.filter { unread.contains($0.id) }.map(\.name)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Files").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.soft)
                Spacer()
                if draft.phase != .created { AttachButton { model.attachToFeature(draft.id, urls: $0) }.controlSize(.small) }
            }
            if draft.files.isEmpty {
                Text("Drop documents on the window, or attach them. The helper working at that moment reads them.").font(.system(size: 12)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(draft.files) { f in FileChip(file: f, unread: unread.contains(f.id)) { model.detachFeatureFile(draft.id, file: f.id) } }
            if !unreadNames.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("The helper couldn't open: \(unreadNames.joined(separator: ", "))").font(.system(size: 12)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Try again") { model.resendUnreadFiles(draft.id) }.buttonStyle(.glass).controlSize(.small)
                        .help("Sends \(unreadNames.count == 1 ? "it" : "them") again with the next turn")
                }
            }
            if let problem = model.featureFileProblems[draft.id] {
                Text(problem).font(.system(size: 12)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The whole window while a feature is planned (decision 11). Esc keeps the draft.
struct FeatureFlowView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @Namespace private var lock

    var body: some View {
        let d = model.shownFeature
        VStack(alignment: .leading, spacing: 16) {
            header(d)
            ZStack(alignment: .top) {
                if let d {
                    // The lock (decision 23): the deliverable panel moves up and pins above the plan, one matched geometry id.
                    if d.phase == .deliverable && !d.locked {
                        InterviewStage(draft: d, lock: lock).transition(.opacity)
                    } else {
                        PlanReviewView(draft: d, lock: lock).transition(.opacity)
                    }
                } else {
                    FeatureStart().transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // Files dropped anywhere on a draft go to the helper working at that moment (the start screen takes its own drops).
            .dropDestination(for: URL.self) { urls, _ in
                if let d, d.phase != .created { model.attachToFeature(d.id, urls: urls) }
            }
        }
        .padding(.horizontal, 30).padding(.top, 34).padding(.bottom, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { Backdrop(screen: model.screen) }
        .foregroundStyle(.white)
        .animation(still ? nil : .cherrySpring, value: d?.locked)
        .animation(still ? nil : .cherrySpring, value: model.featureShown)
    }

    private func header(_ d: FeatureDraft?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                // Always the first thing on the left: the way out. Esc does the same. The draft is saved after every change.
                Button { model.closeFeatureFlow() } label: {
                    Label("Close", systemImage: "xmark").labelStyle(.iconOnly).font(.system(size: 15, weight: .semibold)).frame(width: 30, height: 30)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .keyboardShortcut(.cancelAction)
                .help(d == nil ? "Close (Esc)" : "Close (Esc). Your draft is saved; open it again from New Feature… or Overview.")
                .accessibilityLabel(d == nil ? "Close" : "Close and keep the draft")
                Text(d.map { $0.deliverable.feature.isEmpty ? "New feature" : $0.deliverable.feature } ?? "New feature")
                    .font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if let d {
                    Text(d.project).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.soft)
                    Text("Draft saved").font(.system(size: 12)).foregroundStyle(Color.soft)
                }
                Spacer()
                if d != nil { Button("All drafts") { model.featureShown = nil }.buttonStyle(.glass) }
            }
            if let d {
                PhaseTrack(draft: d)
                if let doing = model.featureWork[d.id], d.phase == .review || d.phase == .created { // earlier steps have the checklist or the skeleton
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(doing).font(.system(size: 13)).foregroundStyle(Color.soft)
                    }
                }
                if let problem = model.featureProblems[d.id] {
                    HStack(spacing: 10) {
                        Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        if model.featureWork[d.id] == nil { Button("Try again") { model.retryFeature(d.id) }.buttonStyle(.glass) }
                    }
                } else if model.featureStalled(d), d.phase != .deliverable { // e.g. after a restart; the interview shows its own
                    HStack(spacing: 10) {
                        Text("No helper is working on this draft right now.").font(.system(size: 13)).foregroundStyle(Color.soft)
                        Button("Try again") { model.retryFeature(d.id) }.buttonStyle(.glass)
                    }
                }
            }
        }
    }
}

/// Deliverable → Research → Cards → Check → Review on one glass capsule: a control, so it may be glass (decision 13).
private struct PhaseTrack: View {
    let draft: FeatureDraft
    @Environment(\.accessibilityReduceMotion) private var still
    @Namespace private var pill
    private let phases: [(FeaturePhase, String)] = [(.deliverable, "Deliverable"), (.research, "Research"), (.cards, "Cards"), (.check, "Check"), (.review, "Review")]

    var body: some View {
        let current = phases.firstIndex { $0.0 == draft.phase } ?? phases.count
        HStack(spacing: 6) {
            ForEach(Array(phases.enumerated()), id: \.offset) { i, p in
                if i > 0 { Rectangle().fill(i <= current ? Color.white.opacity(0.6) : Color.white.opacity(0.2)).frame(width: 22, height: 1.5) }
                Text(p.1).font(.system(size: 13, weight: i == current ? .semibold : .regular))
                    .foregroundStyle(i <= current ? Color.white : Color.soft)
                    .padding(.horizontal, 11).padding(.vertical, 5)
                .background { if i == current { Capsule().fill(Color.white.opacity(0.16)).matchedGeometryEffect(id: "phase", in: pill) } }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(i == current ? .isSelected : [])
            }
        }
        .padding(4)
        .glassEffect(.regular, in: .capsule)
        .animation(still ? nil : .cherrySpring, value: draft.phase)
    }
}

/// "Question 3 of about 7 → Scenarios": how far the interview is and which line of the deliverable this question fills (decision 26).
func questionProgress(_ draft: FeatureDraft, _ question: FeatureQuestion) -> String {
    let n = max(1, draft.answers.count + 1)
    let count = draft.size.map { "Question \(n) of about \($0.questionBudget)" } ?? "Question \(n)"
    return question.field.map { "\(count) → \(fieldName($0))" } ?? count
}

/// Pick the project, describe the feature, drop screenshots and links (decision 21). Drafts in progress below.
private struct FeatureStart: View {
    @Environment(AppModel.self) private var model
    @State private var project = ""
    @State private var text = ""
    @State private var attachments: [String] = []
    /// Made before anything is copied, so the files land in the draft's own folder.
    @State private var draftID = UUID().uuidString
    @State private var files: [FeatureFile] = []
    @State private var started = false
    @State private var link = ""
    @State private var dropping = false
    @State private var removing: FeatureDraft?

    var body: some View {
        let ready = !project.isEmpty && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(alignment: .top, spacing: 22) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Describe the feature. An interviewer asks you about the deliverable, one question at a time, then a planner writes every card.")
                        .font(.system(size: 15)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                    Picker("Project", selection: $project) { ForEach(model.snapshot.projects, id: \.self) { Text($0).tag($0) } }
                        .frame(maxWidth: 360)
                    TextEditor(text: $text)
                        .font(.system(size: 15)).frame(minHeight: 180)
                        .scrollContentBackground(.hidden).padding(10)
                        .background(Color.black.opacity(0.42), in: .rect(cornerRadius: 14))
                        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(dropping ? Color.live : Color.white.opacity(0.3), lineWidth: dropping ? 2 : 1) }
                        .dropDestination(for: URL.self) { urls, _ in
                            attachments += urls.filter { !$0.isFileURL }.map(\.absoluteString).filter { !attachments.contains($0) }
                            add(urls.filter(\.isFileURL))
                        }
                        .onDropSessionUpdated { session in
                            switch session.phase {
                            case .entering, .active: dropping = true
                            default: dropping = false
                            }
                        }
                        .accessibilityLabel("What the feature should do")
                    HStack(spacing: 10) {
                        Text("Drop documents, screenshots or links on the text, attach files, or paste a link below.").font(.system(size: 12)).foregroundStyle(Color.soft)
                        Spacer(minLength: 8)
                        AttachButton { withAccess($0, add) }
                    }
                    ForEach(files) { f in
                        FileChip(file: f) { model.discardCopy(f); files.removeAll { $0.id == f.id } }
                    }
                    if let problem = model.featureFileProblems[draftID] {
                        Text(problem).font(.system(size: 12)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        TextField("https://…", text: $link)
                            .textFieldStyle(.plain).padding(.horizontal, 16).frame(height: 36)
                            .background(Color.black.opacity(0.42), in: .capsule)
                            .overlay { Capsule().strokeBorder(Color.white.opacity(0.3)) }
                            .onSubmit(addLink)
                        PaneButton("Add", disabled: link.trimmingCharacters(in: .whitespaces).isEmpty, action: addLink)
                    }
                    ForEach(attachments, id: \.self) { a in
                        HStack {
                            Text(a).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Remove") { attachments.removeAll { $0 == a } }.buttonStyle(.plain).foregroundStyle(Color.soft)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 10))
                    }
                    Button { started = true; model.startFeature(id: draftID, project: project, description: text, attachments: attachments, files: files) } label: {
                        Text("Start the interview").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 22).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(CherryButton())
                    .disabled(!ready)
                    .opacity(ready ? 1 : 0.4)
                    .keyboardShortcut(.return, modifiers: .command)
                }
                .padding(28)
                .frame(maxWidth: 720, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .contentPanel(24)
            drafts
        }
        .onAppear { if project.isEmpty { project = model.project ?? model.snapshot.projects.first ?? "" } }
        .onDisappear { if !started { files.forEach { model.discardCopy($0) } } } // copies of a draft never started
        .confirmationDialog("Throw away this draft?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { d in
            Button("Throw away", role: .destructive) { model.removeFeatureDraft(d.id) }
        } message: { _ in Text("Its answers and the copies of its files are gone. Nothing was created yet.") }
    }

    /// Copies the files into the draft's folder as they come, so a file that moves later is still there.
    private func add(_ urls: [URL]) {
        for url in urls { if let f = model.prepareFeatureFile(url, draft: draftID, have: files) { files.append(f) } }
    }

    private func addLink() {
        let l = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !l.isEmpty else { return }
        if !attachments.contains(l) { attachments.append(l) }
        link = ""
    }

    private var drafts: some View {
        let active = model.featureDrafts.active, archived = model.featureDrafts.archived
        return ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(active.isEmpty ? "No drafts" : "Drafts").font(.system(size: 14, weight: .semibold)).padding(.bottom, 4)
                ForEach(active) { row($0, archived: false) }
                if !archived.isEmpty {
                    Text("Archived after 14 days untouched").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.soft).padding(.top, 12)
                    ForEach(archived) { row($0, archived: true) }
                }
                if let rate = model.recommendationShare {
                    Text("You took the recommendation \(Int((rate * 100).rounded()))% of the time").font(.system(size: 12)).foregroundStyle(Color.soft).padding(.top, 12)
                }
            }
            .padding(14)
        }
        .frame(width: 300)
    }

    private func row(_ d: FeatureDraft, archived: Bool) -> some View {
        Button { model.openFeatureFlow(d.id) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(featureTitle(d)).fontWeight(.semibold).lineLimit(2).multilineTextAlignment(.leading)
                Text("\(archived ? "Restore · " : "")\(d.phase.rawValue), touched \(age(d.touchedAt, model.now)) ago").font(.system(size: 12)).foregroundStyle(Color.soft)
            }
            .padding(.horizontal, 13).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SoftButton(radius: 12, base: 0.06))
        .contextMenu { Button("Throw away…") { removing = d } }
    }
}

/// An answer on its way from the option to its line in the panel.
private struct Flight: Equatable {
    var text: String
    var field: DeliverableField
    var landed = false
}

/// The question in the centre, the deliverable taking shape on the right (decision 11).
private struct InterviewStage: View {
    let draft: FeatureDraft
    let lock: Namespace.ID
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @Namespace private var flight
    @State private var flying: Flight?
    @State private var glow: DeliverableField?

    private var working: Bool { model.featureWork[draft.id] != nil }

    var body: some View {
        HStack(alignment: .top, spacing: 22) {
            VStack(alignment: .leading, spacing: 14) {
                ZStack(alignment: .top) {
                    if let q = draft.open {
                        QuestionCard(question: q, progress: questionProgress(draft, q), flying: flying, flight: flight, send: send)
                            .id(q.id)
                            .transition(slide)
                    } else if !working, model.lockProposals[draft.id] != nil {
                        LockCard(draft: draft).transition(slide)
                    } else if working {
                        SkeletonQuestion(label: "Reading the code…").transition(.opacity)
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(waiting).font(.system(size: 15)).foregroundStyle(.secondary)
                            if model.featureStalled(draft), model.featureProblems[draft.id] == nil {
                                Button("Try again") { model.retryFeature(draft.id) }.buttonStyle(.glass)
                            }
                        }
                        .padding(34).frame(maxWidth: .infinity, alignment: .leading)
                        .contentPanel(24)
                        .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                HStack {
                    Spacer()
                    Button("That's enough") { model.lockFeature(draft.id, enough: true) }
                        .buttonStyle(.glass)
                        .disabled(working || draft.deliverable.feature.isEmpty)
                        .help("Locks the deliverable now. Open lines are filled with defaults, marked as such.")
                }
            }
            .frame(maxWidth: .infinity)
            DeliverablePanel(draft: draft, lock: lock, flight: flight, flying: flying, glow: glow, working: working)
                .frame(width: 360)
        }
        // The answer in flight is drawn above both columns, so neither scroll view clips it.
        .overlay(alignment: .topLeading) {
            if let f = flying {
                chip(f.text)
                    .matchedGeometryEffect(id: f.landed ? "to" : "from", in: flight, properties: .position, anchor: .center, isSource: false)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .animation(still ? nil : .cherrySpring, value: draft.open?.id)
        .animation(still ? nil : .cherrySpring, value: model.lockProposals[draft.id] != nil)
    }

    private var waiting: String {
        model.featureStalled(draft) ? "The interviewer is not working on this draft right now." : "The interviewer is thinking about the next question."
    }

    private func chip(_ text: String) -> some View {
        Text(text).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            .foregroundStyle(.black) // no red behind text
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Color.white, in: .capsule)
            .frame(maxWidth: 300)
    }

    private var slide: AnyTransition {
        if still { return .opacity }
        return .asymmetric(insertion: .offset(x: 56).combined(with: .opacity), removal: .offset(x: -72).combined(with: .opacity))
    }

    /// The choice lights up, then flies into its line with a short glow, then the answer goes to the interviewer.
    private func send(_ chosen: [String], _ typed: String?, _ shown: String) {
        guard let field = draft.open?.field, !still else { model.answerFeature(draft.id, chosen: chosen, typed: typed); return }
        flying = Flight(text: shown, field: field)
        Task {
            try? await Task.sleep(for: .milliseconds(220))
            withAnimation(.cherrySpring) { flying?.landed = true }
            try? await Task.sleep(for: .milliseconds(420))
            model.answerFeature(draft.id, chosen: chosen, typed: typed)
            withAnimation(.easeOut(duration: 0.2)) { flying = nil; glow = field }
            try? await Task.sleep(for: .milliseconds(700))
            withAnimation(.easeOut(duration: 0.6)) { glow = nil }
        }
    }
}

/// Like a decision: the recommendation first, 1 to 3 alternatives, a free answer, keys 1–4 and ↩ (decision 12).
/// Every option has the same size and style; the recommendation is told by its badge and reason, not by size or red (anchoring).
private struct QuestionCard: View {
    let question: FeatureQuestion
    let progress: String
    let flying: Flight?
    let flight: Namespace.ID
    let send: (_ chosen: [String], _ typed: String?, _ shown: String) -> Void
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var picked: Set<String> = []
    @State private var decided: String?
    @State private var typed = ""
    @FocusState private var typing: Bool

    private var options: [FeatureQuestion.Option] { [question.recommended] + question.alternatives.prefix(3) }
    private let own = "\u{0}own"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(progress).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).monospacedDigit()
                    Text(question.text).font(.system(size: 28, weight: .semibold)).tracking(-0.4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Text(question.why).font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if question.multiSelect { Text("Choose all that apply").font(.system(size: 13, weight: .medium)) }
                }
                ForEach(Array(options.enumerated()), id: \.offset) { i, o in option(o, index: i) }
                if question.multiSelect {
                    Button { sendPicked() } label: {
                        Text(picked.count == 1 ? "Take the one chosen" : "Take the \(picked.count) chosen").fontWeight(.semibold).padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    .buttonStyle(.glassProminent).tint(Color.cherry).controlSize(.large)
                    .overlay {
                        if let f = flying, decided != own, !options.contains(where: { $0.label == f.text }) { Color.clear.matchedGeometryEffect(id: "from", in: flight, isSource: true) }
                    }
                    .disabled(picked.isEmpty || decided != nil)
                    .keyboardShortcut(typing ? nil : KeyboardShortcut.defaultAction)
                }
                ownAnswer
            }
            .padding(.horizontal, 34).padding(.vertical, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 24))
        .contentPanel(24)
        .background { keys }
        .onAppear { if question.multiSelect { picked = [question.recommended.label] } }
    }

    /// Keys 1–4 pick (or tick) an option. Off while he types, so digits go into the text.
    @ViewBuilder private var keys: some View {
        if !typing, decided == nil {
            ForEach(Array(options.enumerated()), id: \.offset) { i, o in
                Button("") { pick(o) }
                    .keyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: [])
                    .opacity(0).frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private func option(_ o: FeatureQuestion.Option, index i: Int) -> some View {
        let recommended = i == 0
        let on = question.multiSelect ? picked.contains(o.label) : decided == o.label
        let label = HStack(alignment: .top, spacing: 12) {
            Text("\(i + 1)").font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .frame(width: 22, height: 22).background(Color.white.opacity(0.14), in: .rect(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if recommended {
                    Text("Recommended").font(.system(size: 11, weight: .semibold)).textCase(.uppercase).tracking(0.4)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .overlay { Capsule().strokeBorder(Color.white.opacity(0.55), lineWidth: 1) }
                        .padding(.bottom, 2)
                }
                Text(o.label).font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.leading)
                if !o.detail.isEmpty { Text(o.detail).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.leading) }
                if recommended, let reason = question.checked, !reason.isEmpty { // why it is recommended: what the interviewer found
                    Text(reason).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(reason)
                }
            }
            Spacer(minLength: 0)
            if question.multiSelect { Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 18)).accessibilityHidden(true) }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 18).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            // Where the answer starts its flight; the chip itself is drawn by InterviewStage.
            if let f = flying, decided != own, f.text == o.label { Color.clear.frame(width: 120, height: 26).padding(.leading, 18).matchedGeometryEffect(id: "from", in: flight, isSource: true) }
        }

        let button = Button { pick(o) } label: { label }
            .accessibilityAddTraits(on ? .isSelected : [])
            .modifier(Picked(decided: decided != nil, chosen: question.multiSelect ? picked.contains(o.label) : decided == o.label, still: still))
        button.buttonStyle(SoftButton(radius: 16, base: on ? 0.22 : 0.1))
            .keyboardShortcut(recommended && !typing && decided == nil && !question.multiSelect ? KeyboardShortcut.defaultAction : nil) // ↩ takes the recommendation
    }

    private func pick(_ o: FeatureQuestion.Option) {
        guard decided == nil else { return }
        if question.multiSelect {
            if picked.contains(o.label) { picked.remove(o.label) } else { picked.insert(o.label) }
            return
        }
        decided = o.label
        send([o.label], nil, o.label)
    }

    private func sendPicked() {
        guard decided == nil, !picked.isEmpty else { return }
        let chosen = options.map(\.label).filter { picked.contains($0) }
        decided = chosen.first
        send(chosen, nil, chosen.count == 1 ? chosen[0] : "\(chosen.count) chosen")
    }

    private var ownAnswer: some View {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        func go() {
            guard !text.isEmpty, decided == nil else { return }
            decided = own
            send(question.multiSelect ? options.map(\.label).filter { picked.contains($0) } : [], text, text)
        }
        return HStack(spacing: 8) {
            TextField("Or answer in your own words", text: $typed, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .focused($typing)
                .padding(.horizontal, 18).padding(.vertical, 11)
                .background(Color.black.opacity(0.42), in: .rect(cornerRadius: 21))
                .overlay { RoundedRectangle(cornerRadius: 21).strokeBorder(Color.white.opacity(0.34)) }
                .onSubmit(go)
                .overlay(alignment: .leading) {
                    if let f = flying, decided == own, f.text == text { Color.clear.frame(width: 120, height: 26).padding(.leading, 18).matchedGeometryEffect(id: "from", in: flight, isSource: true) }
                }
            Button("Send", action: go).buttonStyle(.glass).controlSize(.large).disabled(text.isEmpty || decided != nil)
        }
        .modifier(Picked(decided: decided != nil, chosen: decided == own, still: still))
    }
}

/// Once something was chosen it lights up and the rest dim, as in Decisions.
private struct Picked: ViewModifier {
    let decided: Bool, chosen: Bool, still: Bool
    func body(content: Content) -> some View {
        content
            .brightness(decided && chosen ? 0.12 : 0)
            .opacity(decided && !chosen ? 0.35 : 1)
            .disabled(decided)
            .animation(still ? nil : .easeOut(duration: 0.2), value: decided)
    }
}

/// The deliverable as the interview builds it. A filled line can be clicked to reopen it (decision 14).
private struct DeliverablePanel: View {
    let draft: FeatureDraft
    let lock: Namespace.ID
    let flight: Namespace.ID
    let flying: Flight?
    let glow: DeliverableField?
    let working: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("The deliverable").font(.system(size: 14, weight: .semibold)).padding(.bottom, 8)
                ForEach(DeliverableField.allCases, id: \.self) { line($0) }
                FeatureFilesBox(draft: draft).padding(.horizontal, 10).padding(.top, 12)
                Text(working ? "Lines can be reopened once the interviewer has written." : "Click a filled line to change it. The interviewer asks again only what it affects.")
                    .font(.system(size: 12)).foregroundStyle(Color.soft).padding(.top, 10).fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .contentPanel(22)
        .matchedGeometryEffect(id: "deliverable", in: lock) // on the lock it moves up and pins above the plan
    }

    @Environment(AppModel.self) private var model

    private func line(_ field: DeliverableField) -> some View {
        let value = deliverableLine(draft.deliverable, field)
        let filled = !value.isEmpty
        return Button { model.reopenFeatureLine(draft.id, field) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(fieldName(field)).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.soft)
                    if draft.deliverable.defaulted.contains(field) { Text("default").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.amber) }
                }
                Text(filled ? value : "Not settled yet").font(.system(size: 14)).foregroundStyle(filled ? Color.white : Color.soft.opacity(0.7))
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .overlay(alignment: .bottomLeading) {
                if let f = flying, f.field == field { // where the answer lands; InterviewStage draws it
                    Color.clear.frame(width: 120, height: 26).matchedGeometryEffect(id: "to", in: flight, isSource: true)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(glow == field ? 0.18 : 0), in: .rect(cornerRadius: 10))
        }
        .buttonStyle(SoftButton(radius: 10))
        .disabled(!filled || working || draft.locked)
        .accessibilityHint(filled ? "Reopens this line" : "")
    }
}

/// Nothing material is open: he locks it, renames the feature, or adds one more thing (decisions 15 and 21).
private struct LockCard: View {
    let draft: FeatureDraft
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var more = ""
    @FocusState private var typingMore: Bool

    var body: some View {
        let proposal = model.lockProposals[draft.id] ?? draft.deliverable
        VStack(alignment: .leading, spacing: 16) {
            Text("Lock the deliverable?").font(.system(size: 28, weight: .semibold)).tracking(-0.4)
            Text("The interviewer has nothing material left to ask. Once locked, research starts and a planner writes the cards from it.")
                .font(.system(size: 15)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            if !proposal.promise.isEmpty { Text(proposal.promise).font(.system(size: 17, weight: .medium)).fixedSize(horizontal: false, vertical: true) }
            ForEach(proposal.scenarios, id: \.id) { s in
                Text("\(s.id)  \(s.text)").font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Feature name, on every card's Topic: line").font(.system(size: 13, weight: .medium))
                TextField("Feature name", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 360)
            }
            Button { model.lockFeature(draft.id, name: name) } label: {
                Text("Lock it and plan the cards").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 22).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(CherryButton())
            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            .keyboardShortcut(typingMore ? nil : .defaultAction) // Return in "One more thing…" asks, it never locks
            HStack(spacing: 8) {
                TextField("One more thing…", text: $more)
                    .textFieldStyle(.plain).padding(.horizontal, 18).frame(height: 40)
                    .background(Color.black.opacity(0.42), in: .capsule)
                    .overlay { Capsule().strokeBorder(Color.white.opacity(0.34)) }
                    .focused($typingMore)
                    .onSubmit { model.oneMoreThing(draft.id, more); more = "" }
                PaneButton("Ask", disabled: more.trimmingCharacters(in: .whitespaces).isEmpty) { model.oneMoreThing(draft.id, more); more = "" }
            }
        }
        .padding(.horizontal, 34).padding(.vertical, 30)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentPanel(24)
        .onAppear { name = draft.deliverable.feature }
    }
}

/// While the interviewer writes the next question: the shape of a question card, its text redacted, with a light passing over it
/// (still with Reduce Motion).
private struct SkeletonQuestion: View {
    let label: String
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(label).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("What should the feature promise to the people who use it?").font(.system(size: 28, weight: .semibold))
                    Text("Every card is checked against this one sentence, so it is asked first.").font(.system(size: 15))
                }
                ForEach(0..<3, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("An option the interviewer suggests").font(.system(size: 15, weight: .semibold))
                        Text("A line that says what it means").font(.system(size: 13))
                    }
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 16))
                }
            }
            .redacted(reason: .placeholder)
            .modifier(Shimmer())
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 34).padding(.vertical, 30)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentPanel(24)
        .accessibilityElement(children: .combine)
    }
}

/// A soft light that passes over placeholder content. Off with Reduce Motion.
private struct Shimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var x: CGFloat = -0.5

    func body(content: Content) -> some View {
        content
            .overlay {
                if !still {
                    GeometryReader { g in
                        LinearGradient(colors: [.clear, .white.opacity(0.16), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: g.size.width * 0.45)
                            .offset(x: x * g.size.width)
                    }
                    .mask { content }
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                guard !still else { return }
                withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) { x = 1.1 }
            }
    }
}
