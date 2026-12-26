import CherryCore
import SwiftUI
import UniformTypeIdentifiers

/// The window toolbar's way into New feature, on every screen: one control (UI3 C7). A click starts a new feature; when drafts are
/// in progress its menu lists them. Untinted (UI3 C8): the red belongs to what needs him. ⌘N does the same from the File menu.
struct NewFeatureButton: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let drafts = model.featureDrafts.active.sorted { $0.touchedAt > $1.touchedAt }
        if drafts.isEmpty {
            Button(String(localized: "New Feature…", table: "Feature", bundle: .cherry), systemImage: "sparkles") { model.openFeatureFlow() }
                .labelStyle(.titleAndIcon)
                .help(String(localized: "Describe a feature, answer a few questions, get every card and an estimate (⌘N)", table: "Feature", bundle: .cherry))
        } else {
            Menu {
                Section(String(localized: "\(drafts.count) drafts", table: "Feature", bundle: .cherry)) {
                    ForEach(drafts) { d in
                        Button { model.openFeatureFlow(d.id) } label: {
                            Text(featureTitle(d))
                            Text(draftStatus(d, now: model.now))
                        }
                    }
                }
            } label: {
                Label(String(localized: "New Feature…", table: "Feature", bundle: .cherry), systemImage: "sparkles").labelStyle(.titleAndIcon)
            } primaryAction: {
                model.openFeatureFlow()
            }
            .help(String(localized: "Plan a new feature (⌘N). Its menu has the \(drafts.count) drafts in progress.", table: "Feature", bundle: .cherry))
        }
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
        if let stages = d.stages { shownStagesText(stages) } else {
        switch d.runsIn {
        case .production: String(localized: "Production", table: "Feature", bundle: .cherry)
        case .test(let env): String(localized: "Test: \(env)", table: "Feature", bundle: .cherry)
        case nil: ""
        }
        }
    case .outOfScope: d.outOfScope.joined(separator: "\n")
    case .steps: d.steps
    case .link: d.link
    }
}

func fieldName(_ field: DeliverableField) -> String {
    switch field {
    case .name: String(localized: "Name", table: "Feature", bundle: .cherry)
    case .promise: String(localized: "Promise", table: "Feature", bundle: .cherry)
    case .scenarios: String(localized: "Scenarios", table: "Feature", bundle: .cherry)
    case .runsIn: String(localized: "Stages", table: "Feature", bundle: .cherry)
    case .outOfScope: String(localized: "Out of scope", table: "Feature", bundle: .cherry)
    case .steps: String(localized: "Steps to try it", table: "Feature", bundle: .cherry)
    case .link: String(localized: "Link", table: "Feature", bundle: .cherry)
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
            .opacity(disabled ? 0.45 : 1)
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
        Button(String(localized: "Attach…", table: "Feature", bundle: .cherry), systemImage: "paperclip") { importing = true }
            .buttonStyle(.glass)
            .help(String(localized: "Attach documents for the helpers to read: PDF, images, text, Word and more, up to 25 MB each", table: "Feature", bundle: .cherry))
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { withAccess(urls, attach) }
            }
    }
}

/// The one ✕ of every chip: a 24 pt target with a focus ring.
private struct ChipRemove: View {
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 24, height: 24) }
            .buttonStyle(IconButton(size: 24))
            .foregroundStyle(.secondary)
            .help(label)
            .accessibilityLabel(label)
    }
}

/// One attached file: its name and size, and a ✕ that takes it off. A light fill, not glass (it is content). As wide as its text.
struct FileChip: View {
    let file: FeatureFile
    var unread = false
    let remove: () -> Void
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: unread ? "exclamationmark.triangle.fill" : "doc").font(.system(size: 12)).foregroundStyle(unread ? Color.amber : Color.secondary).accessibilityHidden(true)
            Text(file.name).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220, alignment: .leading).help(file.name)
            Text(fileSize(file.bytes)).font(.system(size: 13)).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            ChipRemove(label: String(localized: "Remove \(file.name). No helper is given it from now on.", table: "Feature", bundle: .cherry), action: remove)
        }
        .padding(.leading, 10).padding(.trailing, 2).padding(.vertical, 2)
        .background(Color.white.opacity(0.08), in: .capsule)
        .accessibilityElement(children: .contain)
    }
}

/// A link found in the description. Its ✕ takes it out of the text.
struct LinkChip: View {
    let link: String
    let remove: () -> Void
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "link").font(.system(size: 12)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(link.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: ""))
                .font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle).frame(maxWidth: 260, alignment: .leading).help(link)
            ChipRemove(label: String(localized: "Remove the link \(link) from the description", table: "Feature", bundle: .cherry), action: remove)
        }
        .padding(.leading, 10).padding(.trailing, 2).padding(.vertical, 2)
        .background(Color.white.opacity(0.08), in: .capsule)
        .accessibilityElement(children: .contain)
    }
}

/// The files of a draft, in the header's paperclip popover: the chips, Attach…, why a file was not attached,
/// and the files a helper could not open, with Try again. In the review, files the planner has not seen can be sent to it.
struct FeatureFilesBox: View {
    let draft: FeatureDraft
    @Environment(AppModel.self) private var model

    var body: some View {
        let unread = Set(model.featureUnread[draft.id] ?? [])
        let unreadNames = draft.files.filter { unread.contains($0.id) }.map(\.name)
        let waiting = model.filesWaitingForPlanner(draft)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Files", tableName: "Feature", bundle: .cherry).font(.system(size: 15, weight: .semibold))
                Spacer()
                if draft.phase != .created { AttachButton { model.attachToFeature(draft.id, urls: $0) }.controlSize(.small) }
            }
            if draft.files.isEmpty {
                Text("Drop documents on the window, or attach them. The helper working at that moment reads them.", tableName: "Feature", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            FlowLayout(spacing: 6) {
                ForEach(draft.files) { f in FileChip(file: f, unread: unread.contains(f.id)) { model.detachFeatureFile(draft.id, file: f.id) } }
            }
            if !unreadNames.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("The helper couldn't open: \(unreadNames.joined(separator: ", "))", tableName: "Feature", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(String(localized: "Try again", table: "Feature", bundle: .cherry)) { model.resendUnreadFiles(draft.id) }.buttonStyle(.glass).controlSize(.small)
                        .help(unreadNames.count == 1 ? String(localized: "Sends it again with the next turn", table: "Feature", bundle: .cherry) : String(localized: "Sends them again with the next turn", table: "Feature", bundle: .cherry))
                }
            }
            if !waiting.isEmpty, draft.phase == .review {
                // He attached something without asking for anything: one click sends it with a default request.
                Button(waiting.count == 1 ? String(localized: "Ask the planner to use it", table: "Feature", bundle: .cherry) : String(localized: "Ask the planner to use them", table: "Feature", bundle: .cherry)) { model.askPlannerToUseFiles(draft.id) }
                    .buttonStyle(.glass)
                    .disabled(model.featureWork[draft.id] != nil)
                    .help(String(localized: "Sends \(waiting.map(\.name).joined(separator: ", ")) to the planner, asking it to use the documents where they matter", table: "Feature", bundle: .cherry))
            }
            if let problem = model.featureFileProblems[draft.id] {
                Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(width: 380, alignment: .leading)
    }
}

/// What the flow's parts share while it is open: the lock card's name, the planner request, the card in the inspector, and the
/// Create sequence. Kept out of the model because none of it outlives the window.
@Observable final class FlowUI {
    var lockName = ""
    var lockDimmed = false
    var request = ""
    /// The card open in the inspector.
    var editing: String?
    var unsaved = false
    var askDiscard = false
    /// Which side the next question comes from: false after a line was reopened.
    var forward = true
    var create: CreateRun?
    /// The cards have left. Apart from `create`, and read only by each card's `FlyToPill`, so sending them redraws no board.
    var launch: CreateLaunch?
    /// How many cards the pill counts. Apart from `create`, so the count going up redraws the pill and nothing else (CF-335).
    var landed = 0
    /// Create was pressed and the cards are being made; the button stays until they fly.
    var creating = false
    /// The card panel has left the view, not only been asked to close. PlanReviewView sets it (CF-419).
    var inspectorCollapsed = true
    /// From Create pressed until the flow closes no card opens, so the editor can't come back mid-Create (CF-419).
    /// A refused Create clears it.
    var createLocked = false
    /// Where the "in To Do" pill and the board are. Read once, when the cards leave; no view reads them while it draws.
    /// The pointer is over Create: the card editor's outside click lets that click through, so Create can explain (CF-421 F4).
    @ObservationIgnored var overCreate = false
    @ObservationIgnored var pillFrame: CGRect = .zero
    @ObservationIgnored var boardFrame: CGRect = .zero

    /// Opens a card in the editor, unless Create is running.
    @MainActor func open(_ ref: String?) {
        guard !createLocked else { return }
        editing = ref
    }

    /// Closes the card editor one main actor turn later and with no animation, so the inspector never collapses in the same
    /// update as another change: AppKit traps when the split view's collapse forces a layout mid-update (CF-418).
    /// Skipped when another card was opened in between.
    @MainActor func closeEditor() {
        let ref = editing
        Task { @MainActor in
            guard self.editing == ref else { return }
            withTransaction(Transaction(animation: nil)) { self.editing = nil }
        }
    }

    /// Closes the card editor and returns once the inspector has collapsed, so nothing else changes the window while the
    /// split view lays out (CF-419: AppKit traps when the toolbar dirties constraints during that layout). At most 2 s.
    @MainActor func closeEditorAndWait() async {
        if editing != nil { withTransaction(Transaction(animation: nil)) { editing = nil } }
        await waitForInspector()
    }

    /// Returns once no inspector collapse is pending, at most 2 s; on timeout it notes it and goes on.
    @MainActor func waitForInspector() async {
        let end = ContinuousClock.now + .seconds(2)
        while !inspectorCollapsed {
            guard ContinuousClock.now < end else { FlyProbe.note("inspector wait timed out"); return }
            // A short sleep, not Task.yield: the run loop must get its turn to commit the collapse.
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// The cards flying into To Do after Create (UI3 D8). Set when the pill appears and when the flow closes, never once per card
/// (CF-335): the board does not read it, the cards read only `flight`.
struct CreateRun: Equatable {
    var flight: CreateFlight
    var closed = false
    var total: Int { flight.legs.count }
}

/// Where the cards fly to (.zero when the pill was never seen), and the part of the board on screen when they left. A card
/// outside it fades where it is instead of flying in from off screen.
struct CreateLaunch: Equatable {
    var target: CGPoint
    var viewport: CGRect
}

/// The whole window while a feature is planned (decision 11). Esc keeps the draft.
struct FeatureFlowView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @Namespace private var lock
    @Namespace private var header
    @Namespace private var action
    @State private var ui = FlowUI()
    @State private var showFiles = false
    @State private var dropping = false

    var body: some View {
        let d = model.shownFeature
        VStack(alignment: .leading, spacing: 14) {
            headerBar(d)
            eyebrow(d)
            if let d { status(d) }
            // One container for the stage: the deliverable shell morphs into the pinned strip on the lock (decision 23), and the
            // Create button into the "in To Do" pill. Its spacing stays below every gap between its glass pieces.
            GlassEffectContainer(spacing: 8) {
                ZStack(alignment: .top) {
                    if let d {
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
                .safeAreaBar(edge: .bottom) { ActionBar(draft: d, ns: action).padding(.top, 12) }
            }
        }
        .padding(.horizontal, 30).padding(.top, 34).padding(.bottom, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .coordinateSpace(.named("flow"))
        .foregroundStyle(.white)
        .environment(ui)
        // Files dropped anywhere go to the helper working at that moment, or to the start form.
        .dropDestination(for: URL.self) { urls, _ in
            dropping = false
            if let d { if d.phase != .created { model.attachToFeature(d.id, urls: urls) } } else { model.addToStartForm(urls) }
        }
        .onDropSessionUpdated { session in
            switch session.phase {
            case .entering, .active: dropping = d?.phase != .created
            default: dropping = false
            }
        }
        .overlay { if dropping { dropOverlay(d) } }
        .overlay(alignment: .bottom) {
            if model.featureOpen, let text = model.notice {
                Text(text).padding(.horizontal, 22).padding(.vertical, 13)
                    .surfaceCapsule()
                    .transition(still ? AnyTransition.opacity : AnyTransition.move(edge: .bottom).combined(with: .opacity))
                    .padding(.bottom, 76)
                    .allowsHitTesting(false)
            }
        }
        .confirmationDialog(String(localized: "Discard changes?", table: "Feature", bundle: .cherry), isPresented: $ui.askDiscard) {
            Button(String(localized: "Discard", table: "Feature", bundle: .cherry), role: .destructive) { ui.unsaved = false; ui.closeEditor() }
        } message: { Text(ui.editing.map { String(localized: "The text you changed in \($0) is lost.", table: "Feature", bundle: .cherry) } ?? String(localized: "The text you changed in this card is lost.", table: "Feature", bundle: .cherry)) }
        .animation(Motion.a(Motion.morph, still), value: d?.locked)
        .animation(Motion.a(Motion.move, still), value: model.featureShown)
        .animation(Motion.a(Motion.snap, still), value: dropping)
        .animation(still ? nil : .cherrySpring, value: model.notice)
        .onChange(of: model.featureShown) { _, _ in ui = FlowUI() }
        .onChange(of: ObjectIdentifier(ui), initial: true) { VisualPlanProbe.flowShown(ui) } // only with --visual-plan-probe (CF-591)
        .modifier(DeleteDraftDialog())
    }

    /// Esc and ✕: nothing while the cards are being created (the flow must not close halfway); skip the Create sequence to its end;
    /// close the card editor (asking first if its text changed); else close the flow.
    private func close() {
        if ui.creating && ui.create == nil { return }
        if ui.create != nil { finishCreate(); return }
        if ui.editing != nil {
            if ui.unsaved { ui.askDiscard = true } else { ui.closeEditor() }
            return
        }
        model.closeFeatureFlow()
    }

    private func finishCreate() {
        guard var run = ui.create, !run.closed else { return }
        run.closed = true
        ui.create = run
        ui.landed = run.total
        // Same gate as the normal end: a panel close still pending finishes before the toolbar comes back (CF-419).
        Task { @MainActor in
            await ui.waitForInspector()
            model.showCreatedFeature()
        }
    }

    /// Glass capsules side by side in one container: the way out, the phase track, the files, and Delete when a draft is open (UI3 A1).
    /// Siblings, never glass on glass: the buttons on them are plain and the current phase is a light fill inside the track. They sit
    /// 14 pt apart, more than the container's 10, so they stay separate shapes.
    private func headerBar(_ d: FeatureDraft?) -> some View {
        let creating = ui.creating && ui.create == nil
        return GlassEffectContainer(spacing: 10) {
            HStack(spacing: 14) {
                // Always the first thing on the left: the way out. Esc does the same. The draft is saved after every change.
                // While the cards are being created it waits, so the flow never closes halfway through Create.
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(IconButton(size: 32))
                .keyboardShortcut(.cancelAction)
                .disabled(creating)
                .help(creating ? String(localized: "Creating the cards… The window closes by itself once they are in To Do.", table: "Feature", bundle: .cherry)
                       : d == nil ? String(localized: "Close (Esc). What you typed is kept.", table: "Feature", bundle: .cherry)
                       : String(localized: "Close (Esc). Your draft is saved; open it again from New Feature… or Overview.", table: "Feature", bundle: .cherry))
                .accessibilityLabel(d == nil ? String(localized: "Close and keep what you typed", table: "Feature", bundle: .cherry) : String(localized: "Close and keep the draft", table: "Feature", bundle: .cherry))
                .padding(4)
                .surfaceCapsule()
                if let d {
                    PhaseTrack(draft: d, ns: header)
                        .padding(4)
                        .surfaceCapsule()
                        .transition(still ? AnyTransition.opacity : AnyTransition.move(edge: .top).combined(with: .opacity))
                }
                clip(d)
                    .padding(4)
                    .surfaceCapsule()
                if let d {
                    deleteButton(d)
                        .padding(4)
                        .surfaceCapsule()
                        .transition(still ? AnyTransition.opacity : AnyTransition.move(edge: .top).combined(with: .opacity))
                }
            }
        }
        .animation(Motion.a(Motion.move, still), value: d == nil)
    }

    /// Opens the shared delete confirmation for the open draft; never the default action.
    private func deleteButton(_ d: FeatureDraft) -> some View {
        let canDelete = model.canDeleteDraft(d.id)
        return Button { model.askToDeleteDraft(d.id) } label: {
            HStack(spacing: 5) {
                Image(systemName: "trash").font(.system(size: 13, weight: .semibold))
                Text("Delete", tableName: "Feature", bundle: .cherry).font(.system(size: 13, weight: .semibold))
            }
            .padding(.horizontal, 10)
        }
        .buttonStyle(IconButton(size: 32))
        .disabled(!canDelete)
        .help(canDelete ? String(localized: "Delete draft", table: "Feature", bundle: .cherry) : String(localized: "Wait until the cards are created", table: "Feature", bundle: .cherry))
        .accessibilityLabel(String(localized: "Delete draft", table: "Feature", bundle: .cherry))
    }

    /// The paperclip with the number of files; its popover holds them.
    private func clip(_ d: FeatureDraft?) -> some View {
        let count = d?.files.count ?? model.featureStartForm.files.count
        let unread = d.map { !(model.featureUnread[$0.id] ?? []).isEmpty } ?? false
        return Button { showFiles = true } label: {
            HStack(spacing: 4) {
                Image(systemName: "paperclip").font(.system(size: 14, weight: .semibold))
                if count > 0 { Text("\(count)").font(.system(size: 13, weight: .semibold)).monospacedDigit().foregroundStyle(unread ? Color.amber : Color.primary).contentTransition(.numericText(value: Double(count))) }
            }
            .padding(.horizontal, 8)
        }
        .buttonStyle(IconButton(size: 32))
        .help(String(localized: "\(count) files for the helpers", table: "Feature", bundle: .cherry))
        .accessibilityLabel(String(localized: "\(count) files", table: "Feature", bundle: .cherry))
        .popover(isPresented: $showFiles, arrowEdge: .bottom) {
            Group { if let d { FeatureFilesBox(draft: d) } else { StartFiles().padding(18).frame(width: 380, alignment: .leading) } }
                .keepsOpenAcrossApps()
        }
        .animation(Motion.a(Motion.snap, still), value: count)
    }

    /// The feature's name as a 15 pt eyebrow, its project, and a check that shows for a moment after each save (UI3 C10).
    private func eyebrow(_ d: FeatureDraft?) -> some View {
        HStack(spacing: 10) {
            Text(eyebrowTitle(d))
                .font(.system(size: 15, weight: .semibold))
                .contentTransition(.interpolate)
                .accessibilityAddTraits(.isHeader)
            if let d {
                Text(d.project).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                SavedMark(touched: d.touchedAt)
            }
        }
        .animation(Motion.a(Motion.snap, still), value: d?.deliverable.feature)
    }

    private func eyebrowTitle(_ d: FeatureDraft?) -> String {
        guard let feature = d?.deliverable.feature, !feature.isEmpty else { return String(localized: "New feature", table: "Feature", bundle: .cherry) }
        return feature
    }

    /// What a helper is doing, what went wrong, or that nobody is working on the draft, with Try again.
    @ViewBuilder private func status(_ d: FeatureDraft) -> some View {
        // Earlier steps, and the estimate, have the checklist or the shell with their own spinner: one loop on screen at most.
        if let doing = model.featureWork[d.id], d.phase == .review || d.phase == .created, !model.featureEstimating(d.id) {
            HStack(spacing: 10) {
                Working()
                Text(doing).font(.system(size: 13)).foregroundStyle(.secondary)
            }
        }
        if let problem = model.featureProblems[d.id] {
            HStack(spacing: 10) {
                Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if model.featureWork[d.id] == nil { PaneButton(String(localized: "Try again", table: "Feature", bundle: .cherry)) { model.retryFeature(d.id) } }
            }
        } else if model.featureStalled(d), d.phase != .deliverable { // e.g. after a restart; the interview shows its own
            HStack(spacing: 10) {
                Text("No helper is working on this draft right now.", tableName: "Feature", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary)
                PaneButton(String(localized: "Try again", table: "Feature", bundle: .cherry)) { model.retryFeature(d.id) }
            }
        }
    }

    private func dropOverlay(_ d: FeatureDraft?) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28).strokeBorder(Color.live, lineWidth: 2)
            Text((d?.locked ?? false) ? String(localized: "Drop to give to the planner", table: "Feature", bundle: .cherry) : String(localized: "Drop to give to the interviewer", table: "Feature", bundle: .cherry))
                .font(.system(size: 17, weight: .semibold))
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(Color.panel, in: .capsule) // solid: with the glass already on screen, a seventh shape would be one too many
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 1) }
        }
        .padding(8)
        .allowsHitTesting(false)
        .transition(.opacity)
    }
}

/// One shared confirmation dialog for deleting any draft from the Drafts list or the header.
private struct DeleteDraftDialog: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.confirmationDialog(
            String(localized: "Delete this draft?", table: "Feature", bundle: .cherry),
            isPresented: Binding(get: { model.draftToDelete != nil }, set: { if !$0 { model.draftToDelete = nil } }),
            presenting: model.draftToDelete
        ) { id in
            Button(String(localized: "Delete draft", table: "Feature", bundle: .cherry), role: .destructive) {
                Task {
                    if let problem = await model.deleteFeatureDraft(id) { model.say(problem) }
                }
            }
        } message: { id in
            Text(draftDeletionMessage(cards: model.draftDeletionCount(id)))
        }
    }
}

/// A check beside the project that fades in for 1.5 s after a save, and only then.
private struct SavedMark: View {
    let touched: Date
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var shown = false
    @State private var hide: Task<Void, Never>?
    var body: some View {
        Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(.secondary)
            .opacity(shown ? 1 : 0)
            .accessibilityLabel(String(localized: "Draft saved", table: "Feature", bundle: .cherry))
            .accessibilityHidden(!shown)
            .help(String(localized: "Draft saved", table: "Feature", bundle: .cherry))
            .onChange(of: touched) { _, _ in
                withAnimation(Motion.a(Motion.snap, still)) { shown = true }
                hide?.cancel()
                hide = Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    withAnimation(Motion.a(Motion.snap, still)) { shown = false }
                }
            }
    }
}

/// Deliverable → Research → Cards → Check → Review on its own glass capsule in the header. The current phase is a light fill tinted
/// cherry (not glass: glass never sits on glass) that slides from phase to phase; untinted on Review, so Create is the only red
/// there (decision 13, UI3 A1). With Reduce Motion it crossfades instead of sliding.
private struct PhaseTrack: View {
    let draft: FeatureDraft
    let ns: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorSchemeContrast) private var contrast
    private let phases: [(FeaturePhase, String)] = [
        (.deliverable, String(localized: "Deliverable", table: "Feature", bundle: .cherry)), (.research, String(localized: "Research", table: "Feature", bundle: .cherry)),
        (.cards, String(localized: "Cards", table: "Feature", bundle: .cherry)), (.check, String(localized: "Check", table: "Feature", bundle: .cherry)),
        (.review, String(localized: "Review", table: "Feature", bundle: .cherry)),
    ]

    var body: some View {
        let current = phases.firstIndex { $0.0 == draft.phase } ?? phases.count
        HStack(spacing: 4) {
            ForEach(Array(phases.enumerated()), id: \.offset) { i, p in
                if i > 0 { Rectangle().fill(Color.white.opacity(i <= current ? 0.6 : 0.2)).frame(width: 14, height: 1.5).accessibilityHidden(true) }
                step(p.1, index: i, current: current)
            }
        }
        .animation(Motion.a(Motion.morph, still), value: draft.phase)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Phase", table: "Feature", bundle: .cherry))
    }

    private func step(_ title: String, index i: Int, current: Int) -> some View {
        let style: Color = i == current ? .white : i < current ? .primary : .secondary
        return Text(title).font(.system(size: 13, weight: i == current ? .semibold : .regular))
            .foregroundStyle(style)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background { if i == current { marker } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(i == current ? .isSelected : [])
    }

    /// The light fill under the current phase. White text only on it.
    @ViewBuilder private var marker: some View {
        let fill = draft.phase == .review ? Color.white.opacity(0.16) : Color.cherry.opacity(0.55)
        let pill = Capsule().fill(fill).overlay { Capsule().strokeBorder(Color.white.opacity(contrast == .increased ? 0.6 : 0), lineWidth: 1) }
        if still {
            pill.transition(.opacity)
        } else {
            pill.matchedGeometryEffect(id: "now", in: ns)
        }
    }
}

/// The problems as lines, each with its card: the help of "Fix N first".
/// "D3: message", "21 cards: message" or the message alone for a problem of the whole plan: one group's line (CF-421).
func groupTitle(_ g: PlanProblemGroup) -> String {
    switch g.cards.count {
    case 0: g.message
    case 1: "\(g.cards[0]): \(g.message)"
    default: String(localized: "\(g.cards.count) cards: \(g.message)", table: "Feature", bundle: .cherry)
    }
}

/// The help of "Fix N first": each group's line, then how to fix it.
func groupList(_ groups: [PlanProblemGroup]) -> String {
    groups.map { g in [groupTitle(g), g.fix?.how].compactMap { $0 }.joined(separator: "\n") }.joined(separator: "\n\n")
}

/// The button a plan problem's fix offers (CF-421): ask the planner, or register the repo with Add project…; an edit has none.
/// `held`: the card editor has unsaved text, which the planner would not see.
struct PlanFixButton: View {
    let draft: FeatureDraft
    let fix: PlanFix
    let request: String?
    var held = false
    @Environment(AppModel.self) private var model

    var body: some View {
        switch fix.kind {
        case .askPlanner:
            if let request {
                PaneButton(String(localized: "Ask the planner to fix this", table: "Feature", bundle: .cherry),
                           disabled: held || model.featureWork[draft.id] != nil || draft.phase != .review) { model.askForPlanChange(draft.id, request) }
                    .help(String(localized: "The planner revises the plan for this problem; the check runs again.", table: "Feature", bundle: .cherry))
            }
        case .registerRepo(_, let project) where fix.owner == nil: // a repo another project claims can't be registered again
            PaneButton(String(localized: "Register the repo…", table: "Feature", bundle: .cherry), disabled: held) { model.registerRepo(for: project) }
                .help(String(localized: "Opens Add project… for this project; choose the repo's folder there. The draft is kept.", table: "Feature", bundle: .cherry))
        case .registerRepo, .editCard:
            EmptyView()
        }
    }
}

/// One group of plan problems: its line, the cards it is on, how to fix it and the fix's button.
struct ProblemGroupRow: View {
    let draft: FeatureDraft
    let group: PlanProblemGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(groupTitle(group), systemImage: "exclamationmark.triangle.fill").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.amber)
                .fixedSize(horizontal: false, vertical: true)
            if group.cards.count > 1 {
                Text(verbatim: group.cards.joined(separator: ", ")).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let fix = group.fix {
                Text(fix.how).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                PlanFixButton(draft: draft, fix: fix, request: group.request)
            }
        }
    }
}

/// What a blocked Create shows (CF-421): only `reason` when there is one, otherwise each group of problems with its fix.
private struct BlockedCreate: View {
    let draft: FeatureDraft
    let groups: [PlanProblemGroup]
    let reason: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Nothing was created", tableName: "Feature", bundle: .cherry).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if let reason {
                Text(reason).font(.system(size: 13))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(Array(groups.enumerated()), id: \.offset) { _, g in ProblemGroupRow(draft: draft, group: g) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 440)
            }
        }
        .padding(16)
        .frame(width: 420, alignment: .leading)
    }
}

func problemList(_ problems: [PlanProblem]) -> String {
    problems.map { p -> String in
        guard let card = p.card else { return p.message }
        return "\(card): \(p.message)"
    }.joined(separator: "\n")
}

/// "Question 3 of about 7 → Scenarios": how far the interview is and which line of the deliverable this question fills (decision 26).
/// With his question limit (CF-479) it never counts past the limit: "Question 3 of at most 5".
func questionProgress(_ draft: FeatureDraft, _ question: FeatureQuestion) -> String {
    let (n, of, about) = questionCount(draft)
    let count = of.map { about ? String(localized: "Question \(n) of about \($0)", table: "Feature", bundle: .cherry) : String(localized: "Question \(n) of at most \($0)", table: "Feature", bundle: .cherry) }
        ?? String(localized: "Question \(n)", table: "Feature", bundle: .cherry)
    return question.field.map { "\(count) → \(fieldName($0))" } ?? count
}

/// The one bar of actions at the bottom of the flow (UI3 C1): the secondary action leading, the primary trailing with ⌘↩, each its
/// own glass button or capsule side by side in the stage's container, never glass buttons on a glass bar. 12 pt apart, more than
/// the container's 8, so they stay separate shapes; Create still morphs into the "in To Do" pill by its glass id.
/// A disabled primary says what is missing, in plain text between them.
private struct ActionBar: View {
    let draft: FeatureDraft?
    let ns: Namespace.ID
    @Environment(AppModel.self) private var model
    @Environment(FlowUI.self) private var ui
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var reopening = false
    @State private var confirming = false
    @State private var explaining = false

    var body: some View {
        HStack(spacing: 12) {
            if let d = draft { bar(d) } else { start }
        }
        .font(.system(size: 13))
        .frame(minHeight: 44)
        .frame(maxWidth: 1000)
        .frame(maxWidth: .infinity)
        .animation(still ? nil : Motion.morph, value: ui.create) // Reduce Motion: Create becomes the pill at once (CF-335)
        .task(id: draft?.id) {
            guard FlyProbe.pending, let d = draft, d.phase == .review, let n = d.plan?.cards.count else { return }
            FlyProbe.pending = false
            // Its own task: the bar goes away when the flow closes, and the probe goes on after that.
            // As the Create button does: with objections it asks first, and the probe answers in the dialog (CF-419).
            Task { await FlyProbe.run(cards: n, create: { if d.plan?.objections.isEmpty ?? true { create(d) } else { confirming = true } }, closed: { !model.featureOpen }, screen: { model.screen }, reduceMotion: still) }
        }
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
            .foregroundStyle(.white) // only white text on cherry
            .padding(.horizontal, 8)
        }
            .buttonStyle(.glassProminent).tint(Color.cherry).controlSize(.large)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!enabled)
    }

    // MARK: Start

    @ViewBuilder private var start: some View {
        let form = model.featureStartForm
        AttachButton { withAccess($0, model.addToStartForm) }.controlSize(.large)
        Spacer(minLength: 12)
        if !form.ready { missing(form.project.isEmpty ? String(localized: "Pick a project first", table: "Feature", bundle: .cherry)
                                : form.limit == .invalid ? String(localized: "Fix the question limit first", table: "Feature", bundle: .cherry)
                                : String(localized: "Describe the feature first", table: "Feature", bundle: .cherry)) }
        primary(String(localized: "Start the interview", table: "Feature", bundle: .cherry), enabled: form.ready) { model.startFeatureFromForm() }
            .help(String(localized: "Start the interview (⌘↩)", table: "Feature", bundle: .cherry))
    }

    // MARK: A draft

    @ViewBuilder private func bar(_ d: FeatureDraft) -> some View {
        let working = model.featureWork[d.id] != nil
        if d.phase == .deliverable && !d.locked {
            if !working, d.open == nil, model.lockProposals[d.id] != nil {
                Spacer(minLength: 12)
                let named = !ui.lockName.trimmingCharacters(in: .whitespaces).isEmpty
                if !named { missing(String(localized: "Name the feature first", table: "Feature", bundle: .cherry)) }
                primary(String(localized: "Lock and plan", table: "Feature", bundle: .cherry), enabled: named) { lockAndPlan(d, enough: false) }
                    .help(String(localized: "Lock the deliverable and plan the cards (⌘↩)", table: "Feature", bundle: .cherry))
            } else {
                Button(String(localized: "That's enough", table: "Feature", bundle: .cherry)) { lockAndPlan(d, enough: true) }
                    .buttonStyle(.glass).controlSize(.large)
                    .keyboardShortcut("l", modifiers: .command)
                    .disabled(working || d.deliverable.feature.isEmpty || !d.interviewStarted)
                    .help(working ? String(localized: "The interviewer is writing; you can stop once it has asked.", table: "Feature", bundle: .cherry)
                           : !d.interviewStarted ? String(localized: "The interviewer has not started yet.", table: "Feature", bundle: .cherry)
                           : d.deliverable.feature.isEmpty ? String(localized: "The interviewer has not named the feature yet.", table: "Feature", bundle: .cherry)
                           : String(localized: "Locks the deliverable now (⌘L). Open lines are filled with defaults, marked as such.", table: "Feature", bundle: .cherry))
                Spacer(minLength: 12)
                if !working, d.open != nil { missing(String(localized: "Pick an answer above, or press its number", table: "Feature", bundle: .cherry)) }
            }
        } else if let plan = d.plan, d.phase == .review || d.phase == .created, !model.featureEstimating(d.id) {
            if ui.create != nil || (d.phase == .created && !ui.creating) { created(d) } else { review(d, plan, working: working) }
        } else {
            if model.canCancelFeatureWork(d.id) {
                Button(String(localized: "Stop planning", table: "Feature", bundle: .cherry)) { model.cancelFeatureWork(d.id) }
                    .buttonStyle(.glass).controlSize(.large)
                    .help(String(localized: "Stops waiting. The draft is kept; Try again starts this step again.", table: "Feature", bundle: .cherry))
            }
            missing(String(localized: "You can close this window; Cherry Flow tells you when the plan is ready.", table: "Feature", bundle: .cherry))
            Spacer(minLength: 0)
            // A revision asked from the review: the plan is still there, so Create stays and says why it waits (CF-421 F5).
            if let plan = d.plan, working { createButton(d, plan, ready: false, blocked: true, reason: String(localized: "The planner is working", table: "Feature", bundle: .cherry), groups: []) }
        }
    }

    /// The lock card dims, then the deliverable seals into the strip above the plan (UI3 D1).
    private func lockAndPlan(_ d: FeatureDraft, enough: Bool) {
        guard d.interviewStarted else { return } // CF-211: ⌘L on an imported draft before its interview starts
        withAnimation(Motion.a(Motion.snap, still)) { ui.lockDimmed = true }
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            withAnimation(Motion.a(Motion.morph, still)) {
                if enough { model.lockFeature(d.id, enough: true) } else { model.lockFeature(d.id, name: ui.lockName) }
            }
            withAnimation(Motion.a(Motion.snap, still)) { ui.lockDimmed = false }
        }
    }

    @ViewBuilder private func review(_ d: FeatureDraft, _ plan: FeaturePlan, working: Bool) -> some View {
        let blocking = blockingProblems(model.planProblems(d))
        let groups = groupProblems(blocking)
        let waiting = model.filesWaitingForPlanner(d)
        let typed = !ui.request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        @Bindable var ui = ui
        let names = waiting.map(\.name).joined(separator: ", ")
        let prompt = waiting.isEmpty ? String(localized: "Ask the planner…", table: "Feature", bundle: .cherry)
            : waiting.count == 1 ? String(localized: "Ask the planner… (\(names) goes with it)", table: "Feature", bundle: .cherry)
            : String(localized: "Ask the planner… (\(names) go with it)", table: "Feature", bundle: .cherry)
        // One glass capsule for the secondary group: the … menu (plain on the glass) and the field (a solid inset).
        HStack(spacing: 6) {
            Menu {
                Button(String(localized: "Back to the deliverable…", table: "Feature", bundle: .cherry)) { reopening = true }.disabled(working)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 15, weight: .semibold)).frame(width: 28, height: 28).contentShape(.circle)
            }
            .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden)
            .fixedSize()
            .help(String(localized: "More", table: "Feature", bundle: .cherry))
            .accessibilityLabel(String(localized: "More", table: "Feature", bundle: .cherry))
            .confirmationDialog(String(localized: "Reopen the deliverable? This plan and its estimate are dropped.", table: "Feature", bundle: .cherry), isPresented: $reopening) {
                Button(String(localized: "Reopen the deliverable", table: "Feature", bundle: .cherry), role: .destructive) { withAnimation(Motion.a(Motion.morph, still)) { model.backToDeliverable(d.id) } }
            } message: { Text("Locking it again plans the cards afresh.", tableName: "Feature", bundle: .cherry) }
            TextField(prompt, text: $ui.request)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .padding(.horizontal, 14).frame(height: 32)
                .background(Color.black.opacity(0.45), in: .capsule)
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.3)) }
                .disabled(working)
                .onSubmit {
                    if typed { model.askForPlanChange(d.id, ui.request); ui.request = "" } else if !waiting.isEmpty { model.askPlannerToUseFiles(d.id) }
                }
                .help(String(localized: "The planner revises, the check runs again and the estimate updates. Return sends.", table: "Feature", bundle: .cherry))
                .accessibilityLabel(String(localized: "Ask the planner for changes", table: "Feature", bundle: .cherry))
        }
        .padding(.leading, 6).padding(.trailing, 4).padding(.vertical, 4)
        .frame(maxWidth: 500)
        .surfaceCapsule()
        Spacer(minLength: 8)
        if !groups.isEmpty {
            Button { if let card = blocking.first?.card { ui.open(card) } else if ui.editing != nil { ui.closeEditor() } } label: {
                Text("Fix \(groups.count) first", tableName: "Feature", bundle: .cherry).font(.system(size: 13, weight: .semibold)).frame(minHeight: 24)
            }
                .buttonStyle(PlainButton()).foregroundStyle(Color.amber)
                .help(groupList(groups))
        } else if ui.unsaved {
            missing(String(localized: "Save or close the card first", table: "Feature", bundle: .cherry))
        } else if working {
            missing(String(localized: "The planner is working", table: "Feature", bundle: .cherry))
        }
        let ready = blocking.isEmpty && !ui.unsaved && !working && d.phase == .review
        // CF-421: why Create would do nothing. Unsaved text or a working planner is the only reason shown; otherwise the problems.
        let reason: String? = ui.unsaved ? String(localized: "Save or close the card first", table: "Feature", bundle: .cherry)
            : working ? String(localized: "The planner is working", table: "Feature", bundle: .cherry) : nil
        let blocked = !ready && !ui.creating && d.phase == .review && (reason != nil || !groups.isEmpty)
        createButton(d, plan, ready: ready, blocked: blocked, reason: reason, groups: groups)
    }

    /// Create: with ⌘↩. Ready, it creates (asking first when the check still objects); blocked, it opens what stops it,
    /// and nothing is created (CF-421). Gray while blocked.
    @ViewBuilder private func createButton(_ d: FeatureDraft, _ plan: FeaturePlan, ready: Bool, blocked: Bool, reason: String?, groups: [PlanProblemGroup]) -> some View {
        let title = ui.creating ? String(localized: "Creating…", table: "Feature", bundle: .cherry) : String(localized: "Create feature", table: "Feature", bundle: .cherry)
        Button {
            if ready { if plan.objections.isEmpty { create(d) } else { confirming = true } } else if blocked { explaining = true } // nothing is created
        } label: {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 15, weight: .semibold))
                if !ui.creating { Text("⌘↩").font(.system(size: 13, weight: .medium)).opacity(0.75).accessibilityHidden(true) }
            }
                .foregroundStyle(.white)
                .padding(.horizontal, 18).frame(height: 36)
                .surfaceCapsule(tint: blocked ? Color.gray : Color.cherry, id: "action", in: ns)
                .contentShape(.capsule)
                .opacity(ready || blocked ? 1 : 0.45)
        }
        .buttonStyle(PlainButton(radius: 18))
        .keyboardShortcut(.return, modifiers: .command)
        .help(blocked ? String(localized: "Shows what stops the feature from being created (⌘↩).", table: "Feature", bundle: .cherry)
              : String(localized: "All cards are created together in To Do, or none is (⌘↩).", table: "Feature", bundle: .cherry))
        .accessibilityLabel(blocked ? String(localized: "Create feature, blocked: \(reason ?? groups.first?.message ?? "")", table: "Feature", bundle: .cherry) : title)
        .accessibilityHint(blocked ? String(localized: "Shows what stops it and how to fix it", table: "Feature", bundle: .cherry)
                            : String(localized: "Creates every card in To Do, then the deliverable", table: "Feature", bundle: .cherry))
        .onHover { ui.overCreate = $0 }
        .onDisappear { ui.overCreate = false }
        .popover(isPresented: $explaining, arrowEdge: .top) {
            BlockedCreate(draft: d, groups: groups, reason: reason).keepsOpenAcrossApps()
        }
        .confirmationDialog(String(localized: "The check still objects. Create anyway?", table: "Feature", bundle: .cherry), isPresented: $confirming) {
            Button(String(localized: "Create anyway", table: "Feature", bundle: .cherry)) {
                FlyProbe.dialogAnswered()
                // One turn later: not inside the dialog's dismissal transaction (CF-419).
                Task { @MainActor in await Task.yield(); create(d) }
            }
        } message: {
            Text("The refuter still found problems after two rounds of fixes. They are listed under \"The check still objects\".", tableName: "Feature", bundle: .cherry)
        }
    }

    /// The pill the Create button became; its own view, so only it redraws as the count goes up.
    @ViewBuilder private func created(_ d: FeatureDraft) -> some View {
        Spacer(minLength: 0)
        CreatedPill(fallback: ui.creating ? 0 : d.created.count, ns: ns)
        Spacer(minLength: 0)
    }

    /// Create: the button turns into the pill, the cards fly into it a few hundredths apart, then the flow closes on Deliverables.
    /// Esc skips to the end. Nothing here holds input. The timing comes from `CreateFlight`: the cards are sent with one change
    /// and counted in a few steps, so the board is not redrawn once per card. With Reduce Motion the cards are in To Do at once.
    private func create(_ d: FeatureDraft) {
        FlyProbe.createStarted()
        ui.createLocked = true
        let refs = d.plan.map { p in waves(p).flatMap { $0 } } ?? []
        Task {
            // The inspector is closed and collapsed before anything else changes (CF-419); waiting, not timing, keeps them apart.
            await ui.closeEditorAndWait()
            ui.creating = true
            guard await model.createFeature(d.id) else { ui.creating = false; ui.createLocked = false; return }
            let flight = CreateFlight(refs: refs, reduceMotion: still)
            ui.landed = flight.animated ? 0 : flight.legs.count // Reduce Motion: the pill's first frame already shows every card
            ui.launch = nil
            withAnimation(still ? nil : Motion.morph) { ui.create = CreateRun(flight: flight) } // Reduce Motion: no animation at all
            FlyProbe.mark()
            if flight.animated { try? await Task.sleep(for: .milliseconds(300)) } // the pill takes its place first
            guard ui.create?.closed == false else { return }
            let pill = ui.pillFrame
            // The one change that sends every card. .zero: no pill was seen, the cards fade.
            ui.launch = CreateLaunch(target: pill == .zero ? .zero : CGPoint(x: pill.midX, y: pill.midY), viewport: ui.boardFrame)
            FlyProbe.note("cards leave")
            let start = ContinuousClock.now
            for tick in flight.ticks {
                try? await Task.sleep(until: start + .seconds(tick.at), clock: .continuous)
                guard ui.create?.closed == false else { return }
                if flight.animated { withAnimation(Motion.snap) { ui.landed = tick.count } } else { ui.landed = tick.count }
            }
            try? await Task.sleep(until: start + .seconds(flight.closeAfter), clock: .continuous)
            guard var done = ui.create, !done.closed else { return }
            done.closed = true
            FlyProbe.note("flow closes")
            ui.create = done
            ui.landed = done.total
            await ui.waitForInspector() // a collapse still pending finishes before the toolbar comes back (CF-419)
            model.showCreatedFeature()
        }
    }
}

/// "12 in To Do": what the Create button became. It counts the cards as they land, with a small pulse each step.
private struct CreatedPill: View {
    let fallback: Int
    let ns: Namespace.ID
    @Environment(FlowUI.self) private var ui
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let n = ui.create != nil ? ui.landed : fallback
        Label { Text("\(n) in To Do", tableName: "Feature", bundle: .cherry).contentTransition(.numericText(value: Double(n))) } icon: { Image(systemName: "tray.full") }
            .font(.system(size: 15, weight: .semibold)).monospacedDigit()
            .padding(.horizontal, 18).frame(height: 36)
            .surfaceCapsule(id: "action", in: ns)
            .phaseAnimator([1.0, 1.06, 1.0], trigger: n) { v, s in v.scaleEffect(still ? 1 : s) } animation: { _ in Motion.snap }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("flow")) } action: { ui.pillFrame = $0 }
            .accessibilityLabel(String(localized: "\(n) cards in To Do", table: "Feature", bundle: .cherry))
    }
}

/// The start form's files and links as chips. On the start sheet and in the paperclip's popover.
private struct StartFiles: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let form = model.featureStartForm
        VStack(alignment: .leading, spacing: 8) {
            if !form.files.isEmpty || !form.links.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(form.files) { f in FileChip(file: f) { model.removeStartFile(f.id) } }
                    ForEach(form.links, id: \.self) { l in LinkChip(link: l) { model.featureStartForm.text = removingLink(l, from: model.featureStartForm.text) } }
                }
            } else {
                Text("No files yet. Drop documents, screenshots or links on the window, or attach them.", tableName: "Feature", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            if let problem = model.featureFileProblems[form.id] {
                Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The question limit on the start form (CF-479): empty shows "No limit", the default; a whole number from 1 up caps the
/// interview; anything else is refused, and Start waits until it is fixed.
private struct QuestionLimitField: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        let invalid = model.featureStartForm.limit == .invalid
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Question limit", tableName: "Feature", bundle: .cherry).font(.system(size: 13))
                TextField(String(localized: "Question limit", table: "Feature", bundle: .cherry), text: $model.featureStartForm.limitText,
                          prompt: Text("No limit", tableName: "Feature", bundle: .cherry))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 110)
                    .help(String(localized: "Leave it empty to let the interviewer ask as many questions as it needs.", table: "Feature", bundle: .cherry))
            }
            if invalid {
                Text("Type a whole number from 1 up, or leave it empty for no limit.", tableName: "Feature", bundle: .cherry)
                    .font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Like a quick entry: the project, one text with the focus, the files and links under it (decision 21, UI3 C5). Drafts beside it
/// when there are some. Everything here lives in the model, so Esc keeps it.
private struct FeatureStart: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @FocusState private var writing: Bool
    @State private var hoveredDraft: String?

    var body: some View {
        @Bindable var model = model
        let form = model.featureStartForm
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Describe the feature. An interviewer asks you about the deliverable, one question at a time, then a planner writes every card.", tableName: "Feature", bundle: .cherry)
                    .font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Picker(String(localized: "Project", table: "Feature", bundle: .cherry), selection: $model.featureStartForm.project) { ForEach(model.projectsWithAdded, id: \.self) { Text($0).tag($0) } }
                    .pickerStyle(.menu)
                    .fixedSize()
                TextEditor(text: $model.featureStartForm.text)
                    .font(.system(size: 15)).frame(minHeight: 200)
                    .scrollContentBackground(.hidden).padding(12)
                    .focused($writing)
                    .background(alignment: .topLeading) {
                        if form.text.isEmpty {
                            Text("What should it do, for whom, how will you know it works?", tableName: "Feature", bundle: .cherry)
                                .font(.system(size: 15)).foregroundStyle(.secondary)
                                .padding(.horizontal, 17).padding(.vertical, 12)
                                .allowsHitTesting(false)
                        }
                    }
                    .background(Color.black.opacity(0.45), in: .rect(cornerRadius: 14))
                    .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(writing ? 0.5 : 0.25), lineWidth: 1) }
                    .accessibilityLabel(String(localized: "What the feature should do", table: "Feature", bundle: .cherry))
                StartFiles()
                QuestionLimitField()
                Text("Links in the text go to the interviewer. ⌘↩ starts.", tableName: "Feature", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(maxWidth: 720, alignment: .leading)
            .surface(26)
            if !model.featureDrafts.active.isEmpty || !model.featureDrafts.archived.isEmpty { drafts }
        }
        .defaultFocus($writing, true)
        .onAppear {
            if model.featureStartForm.project.isEmpty { model.featureStartForm.project = model.project ?? model.projectsWithAdded.first ?? "" }
            writing = true
        }
    }

    private var drafts: some View {
        let active = model.featureDrafts.active.sorted { $0.touchedAt > $1.touchedAt }, archived = model.featureDrafts.archived
        return ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("Drafts", tableName: "Feature", bundle: .cherry).font(.system(size: 15, weight: .semibold)).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
                ForEach(active) { row($0, archived: false) }
                if !archived.isEmpty {
                    Text("Archived after 14 days untouched", tableName: "Feature", bundle: .cherry).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).padding(.top, 12)
                    ForEach(archived) { row($0, archived: true) }
                }
                if let rate = model.recommendationShare {
                    Text("You took the recommendation \(Int((rate * 100).rounded()))% of the time", tableName: "Feature", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 12)
                }
            }
            .padding(14)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 300)
    }

    private func row(_ d: FeatureDraft, archived: Bool) -> some View {
        let canDelete = model.canDeleteDraft(d.id)
        let hovered = hoveredDraft == d.id
        return HStack(spacing: 4) {
            Button { model.openFeatureFlow(d.id) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(featureTitle(d)).fontWeight(.semibold).lineLimit(2).multilineTextAlignment(.leading)
                    Text((archived ? String(localized: "Restore · ", table: "Feature", bundle: .cherry) : "") + draftStatus(d, now: model.now)).font(.system(size: 13)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 13).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(SoftButton(radius: 12, base: 0.06))
            Button { model.askToDeleteDraft(d.id) } label: {
                Image(systemName: "trash").font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(IconButton(size: 30))
            .foregroundStyle(.secondary)
            .disabled(!canDelete)
            .opacity(hovered ? 1 : 0)
            .allowsHitTesting(hovered)
            .animation(Motion.a(Motion.snap, still), value: hovered)
            .help(canDelete ? String(localized: "Delete draft", table: "Feature", bundle: .cherry) : String(localized: "Wait until the cards are created", table: "Feature", bundle: .cherry))
            .accessibilityLabel(String(localized: "Delete draft", table: "Feature", bundle: .cherry))
        }
        .contentShape(.rect)
        .onHover { inside in
            if inside { hoveredDraft = d.id } else if hoveredDraft == d.id { hoveredDraft = nil }
        }
        .contextMenu {
            Button(String(localized: "Delete draft", table: "Feature", bundle: .cherry), role: .destructive) { model.askToDeleteDraft(d.id) }
                .disabled(!canDelete)
        }
    }
}

/// An answer on its way from the option to its line in the panel.
private struct Flight: Equatable {
    var text: String
    var field: DeliverableField
    var landed = false
}

/// The question in the centre, the deliverable taking shape on the right (decision 11). Two glass pieces, 20 pt apart.
private struct InterviewStage: View {
    let draft: FeatureDraft
    let lock: Namespace.ID
    @Environment(AppModel.self) private var model
    @Environment(FlowUI.self) private var ui
    @Environment(\.accessibilityReduceMotion) private var still
    @Namespace private var flight
    @State private var flying: Flight?
    @State private var glows: [DeliverableField: Int] = [:]

    private var working: Bool { model.featureWork[draft.id] != nil }
    private var proposing: Bool { draft.open == nil && !working && model.lockProposals[draft.id] != nil }
    /// What the shell shows: a question by its id, the lock card, or the wait. Only this swaps; the shell stays.
    private var key: String { draft.open?.id ?? (proposing ? "lock" : "wait") }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            shell.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // Nothing can be reopened before the interviewer's first reply: a follow-up then would miss the first prompt (CF-211).
            DeliverablePanel(draft: draft, lock: lock, flight: flight, flying: flying, glows: glows, working: working || !draft.interviewStarted) { field in
                ui.forward = false // the question it brings back comes from the left
                withAnimation(Motion.a(Motion.move, still)) { model.reopenFeatureLine(draft.id, field) }
            }
            .frame(width: 360)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        // The answer in flight is drawn above both columns, so neither scroll view clips it.
        .overlay(alignment: .topLeading) {
            if let f = flying {
                chip(f.text)
                    .matchedGeometryEffect(id: f.landed ? "to" : "from", in: flight, properties: .position, anchor: .center, isSource: false)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    /// One persistent sheet of glass whose height follows its content; only what is on it swaps (UI3 D2).
    private var shell: some View {
        UpToHeight {
            ScrollView {
                ZStack(alignment: .topLeading) {
                    content.id(key).transition(slide)
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .clipShape(.rect(cornerRadius: 26))
        .surface(26)
        .animation(Motion.a(Motion.move, still), value: key)
    }

    @ViewBuilder private var content: some View {
        if let q = draft.open {
            QuestionContent(question: q, progress: questionProgress(draft, q), flying: flying, flight: flight, send: send)
        } else if proposing {
            LockContent(draft: draft)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                if working {
                    HStack(spacing: 10) {
                        Working()
                        Text("Reading the code…", tableName: "Feature", bundle: .cherry).font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                    }
                    Text(draft.answers.isEmpty ? String(localized: "The interviewer reads your description and the code, then asks its first question.", table: "Feature", bundle: .cherry)
                         : String(localized: "The interviewer is writing the next question.", table: "Feature", bundle: .cherry))
                        .font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    if !draft.interviewStarted && model.knownProject(draft.project) == nil {
                        IdeaProjectPicker(draft: draft) // CF-211: an iPad idea sent without a project
                    } else {
                        Text(model.featureStalled(draft) ? String(localized: "The interviewer is not working on this draft right now.", table: "Feature", bundle: .cherry)
                             : String(localized: "The interviewer is thinking about the next question.", table: "Feature", bundle: .cherry))
                            .font(.system(size: 15)).foregroundStyle(.secondary)
                        if model.featureStalled(draft), model.featureProblems[draft.id] == nil {
                            PaneButton(String(localized: "Try again", table: "Feature", bundle: .cherry)) { model.retryFeature(draft.id) } // a light fill: the sheet is glass already
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }

    private func chip(_ text: String) -> some View {
        Text(text).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            .foregroundStyle(.black) // no red behind text
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Color.white, in: .capsule)
            .frame(maxWidth: 300)
    }

    /// New questions come from the right; one brought back by reopening a line comes from the left.
    private var slide: AnyTransition {
        if still { return .opacity }
        let f = ui.forward
        return .asymmetric(insertion: .offset(x: f ? 40 : -40).combined(with: .opacity), removal: .offset(x: f ? -56 : 56).combined(with: .opacity))
    }

    /// The chip pops up on the choice, flies into its line, the answer goes to the interviewer and the line glows (UI3 D3).
    /// The whole sequence takes under half a second.
    private func send(_ chosen: [String], _ typed: String?, _ shown: String) {
        ui.forward = true
        let target = draft.open?.field
        guard let field = target, !still else {
            withAnimation(Motion.a(Motion.move, still)) { model.answerFeature(draft.id, chosen: chosen, typed: typed) }
            if let target { glow(target) }
            return
        }
        withAnimation(Motion.snap) { flying = Flight(text: shown, field: field) }
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            withAnimation(Motion.land) { flying?.landed = true }
            try? await Task.sleep(for: .milliseconds(330))
            withAnimation(Motion.move) { model.answerFeature(draft.id, chosen: chosen, typed: typed) }
            withAnimation(Motion.snap) { flying = nil }
            glow(field)
        }
    }

    private func glow(_ field: DeliverableField) {
        glows[field, default: 0] += 1
        AccessibilityNotification.Announcement(String(localized: "\(fieldName(field)) filled", table: "Feature", bundle: .cherry)).post()
    }
}

/// An option of a question: a light fill on the glass, a little lighter on hover, lighter still with a hairline when chosen.
/// The recommended one has the hairline too; nothing else sets it apart (no red, no size).
private struct OptionStyle: ButtonStyle {
    let selected: Bool
    let outlined: Bool
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration, selected: selected, outlined: outlined) }
    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool, outlined: Bool
        @State private var over = false
        @Environment(\.accessibilityReduceMotion) private var still
        @Environment(\.colorSchemeContrast) private var contrast
        var body: some View {
            configuration.label
                .contentShape(.rect(cornerRadius: 16))
                .background(Color.white.opacity(selected ? 0.16 : over ? 0.10 : 0.06), in: .rect(cornerRadius: 16))
                .overlay {
                    if selected || outlined { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(contrast == .increased ? 0.6 : selected ? 0.4 : 0.22), lineWidth: 1) }
                }
                .focusRing(16)
                .scaleEffect(configuration.isPressed && !still ? 0.985 : 1)
                .animation(Motion.a(Motion.snap, still), value: configuration.isPressed)
                .animation(Motion.a(Motion.snap, still), value: over)
                .onHover { over = $0 }
        }
    }
}

/// Like a decision: the recommendation first, 1 to 3 alternatives, then "Something else…"; keys 1–4 pick, 5 writes, ↩ takes the
/// recommendation (decision 12). Every option has the same size and fill; the recommendation is told by a hairline and a word.
private struct QuestionContent: View {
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
    @FocusState private var focused: Int?

    private var options: [FeatureQuestion.Option] { [question.recommended] + question.alternatives.prefix(3) }
    private let own = "\u{0}own"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Text(progress).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).monospacedDigit()
                Text(question.text).font(.system(size: 26, weight: .semibold)).tracking(-0.4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                Text(question.why).font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if question.multiSelect { Text("Choose all that apply", tableName: "Feature", bundle: .cherry).font(.system(size: 13, weight: .medium)) }
            }
            .padding(.bottom, 4)
            ForEach(Array(options.enumerated()), id: \.offset) { i, o in option(o, index: i) }
            ownAnswer
            if question.multiSelect {
                Button { sendPicked() } label: {
                    Text("Take the \(picked.count) chosen", tableName: "Feature", bundle: .cherry).font(.system(size: 15, weight: .semibold)).padding(.horizontal, 18).frame(height: 34)
                }
                .buttonStyle(SolidCherry()) // a solid fill, not glass: it sits on the question's sheet of glass
                .overlay {
                    if let f = flying, decided != own, !options.contains(where: { $0.label == f.text }) { Color.clear.matchedGeometryEffect(id: "from", in: flight, isSource: true) }
                }
                .disabled(picked.isEmpty || decided != nil)
                .keyboardShortcut(typing ? nil : KeyboardShortcut.defaultAction)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { keys }
        .defaultFocus($focused, 0)
        .onAppear {
            if question.multiSelect { picked = [question.recommended.label] }
            AccessibilityNotification.Announcement(question.text).post()
        }
    }

    /// Keys 1–4 pick (or tick) an option, 5 goes to "Something else…". Off while he types, so digits go into the text.
    /// Never in the focus loop.
    @ViewBuilder private var keys: some View {
        if !typing, decided == nil {
            ForEach(Array(options.enumerated()), id: \.offset) { i, o in
                Button("") { pick(o) }
                    .keyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: [])
                    .focusable(false)
                    .opacity(0).frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            Button("") { typing = true }
                .keyboardShortcut("5", modifiers: [])
                .focusable(false)
                .opacity(0).frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    private func keycap(_ s: String) -> some View {
        Text(s).font(.system(size: 13, weight: .semibold)).monospacedDigit()
            .frame(width: 24, height: 24).background(Color.white.opacity(0.14), in: .rect(cornerRadius: 6))
            .accessibilityHidden(true)
    }

    private func option(_ o: FeatureQuestion.Option, index i: Int) -> some View {
        let recommended = i == 0
        let on = question.multiSelect ? picked.contains(o.label) : decided == o.label
        let takesReturn = recommended && !typing && decided == nil && !question.multiSelect
        return Button { pick(o) } label: { optionLabel(o, index: i, on: on) }
            .buttonStyle(OptionStyle(selected: on, outlined: recommended))
            .focused($focused, equals: i)
            .accessibilityAddTraits(on ? .isSelected : [])
            .accessibilityHint(recommended ? String(localized: "Recommended. Return takes it.", table: "Feature", bundle: .cherry) : "")
            .modifier(Picked(decided: decided != nil, chosen: on, still: still))
            .keyboardShortcut(takesReturn ? KeyboardShortcut.defaultAction : nil) // ↩ takes the recommendation
    }

    /// Detail text: secondary, or .primary at 0.85 on a chosen option.
    private func detailStyle(_ on: Bool) -> AnyShapeStyle { on ? AnyShapeStyle(Color.primary.opacity(0.85)) : AnyShapeStyle(.secondary) }

    private func optionLabel(_ o: FeatureQuestion.Option, index i: Int, on: Bool) -> some View {
        let recommended = i == 0
        return HStack(alignment: .top, spacing: 12) {
            keycap("\(i + 1)")
            VStack(alignment: .leading, spacing: 3) {
                Text(o.label).font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.leading)
                if !o.detail.isEmpty { Text(o.detail).font(.system(size: 13)).foregroundStyle(detailStyle(on)).multilineTextAlignment(.leading) }
                if recommended, let reason = question.checked, !reason.isEmpty { // why it is recommended: what the interviewer found
                    Text(reason).font(.system(size: 13)).foregroundStyle(detailStyle(on)).lineLimit(1).truncationMode(.tail).help(reason)
                }
            }
            Spacer(minLength: 8)
            if recommended {
                HStack(spacing: 6) {
                    Text("Recommended", tableName: "Feature", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary)
                    if !question.multiSelect { Image(systemName: "return").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true) }
                }
                .padding(.top, 2)
            }
            if question.multiSelect { Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 18)).contentTransition(.symbolEffect(.replace)).accessibilityHidden(true) }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            // Where the answer starts its flight; the chip itself is drawn by InterviewStage.
            if let f = flying, decided != own, f.text == o.label { Color.clear.frame(width: 120, height: 26).padding(.leading, 18).matchedGeometryEffect(id: "from", in: flight, isSource: true) }
        }
    }

    private func pick(_ o: FeatureQuestion.Option) {
        guard decided == nil else { return }
        if question.multiSelect {
            withAnimation(Motion.a(Motion.snap, still)) { if picked.contains(o.label) { picked.remove(o.label) } else { picked.insert(o.label) } }
            return
        }
        decided = o.label
        send([o.label], nil, o.label)
    }

    private func sendPicked() {
        guard decided == nil, !picked.isEmpty else { return }
        let chosen = options.map(\.label).filter { picked.contains($0) }
        decided = chosen.first
        send(chosen, nil, chosen.count == 1 ? chosen[0] : String(localized: "\(chosen.count) chosen", table: "Feature", bundle: .cherry))
    }

    /// "5  Something else…": a row like the others whose text field takes his own words; Return sends them.
    private var ownAnswer: some View {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        func go() {
            guard !text.isEmpty, decided == nil else { return }
            decided = own
            send(question.multiSelect ? options.map(\.label).filter { picked.contains($0) } : [], text, text)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            keycap("5")
            TextField(String(localized: "Something else…", table: "Feature", bundle: .cherry), text: $typed, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .semibold))
                .focused($typing)
                .onSubmit(go)
                .accessibilityLabel(String(localized: "Something else: your own answer. Return sends it.", table: "Feature", bundle: .cherry))
                .overlay(alignment: .leading) {
                    if let f = flying, decided == own, f.text == text { Color.clear.frame(width: 120, height: 26).matchedGeometryEffect(id: "from", in: flight, isSource: true) }
                }
            if !text.isEmpty, decided == nil { Image(systemName: "return").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true) }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(typing ? 0.16 : 0.06), in: .rect(cornerRadius: 16))
        .overlay { if typing { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.4), lineWidth: 1) } }
        .contentShape(.rect(cornerRadius: 16))
        .onTapGesture { typing = true }
        .modifier(Picked(decided: decided != nil, chosen: decided == own, still: still))
        .animation(Motion.a(Motion.snap, still), value: typing)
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
            .animation(Motion.a(Motion.snap, still), value: decided)
    }
}

/// The deliverable as the interview builds it: a sheet of glass that seals into the strip above the plan on the lock.
/// A filled line can be clicked to reopen it (decision 14). Its width never changes, so the text only crossfades.
private struct DeliverablePanel: View {
    let draft: FeatureDraft
    let lock: Namespace.ID
    let flight: Namespace.ID
    let flying: Flight?
    let glows: [DeliverableField: Int]
    let working: Bool
    let reopen: (DeliverableField) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        UpToHeight { ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.open").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("The deliverable", tableName: "Feature", bundle: .cherry).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                }
                .padding(.horizontal, 10).padding(.bottom, 8)
                ForEach(DeliverableField.allCases, id: \.self) { line($0) }
                // CF-479: what was still open when his question limit was reached; the planner gets the same list.
                if let open = draft.deliverable.needsClarification, !open.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Needs clarification", tableName: "Feature", bundle: .cherry).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.amber)
                        ForEach(Array(open.enumerated()), id: \.offset) { _, point in
                            Text(verbatim: point).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                }
                // CF-276/CF-289: next to the stages; on every unlocked draft, and after the lock only when the field was set.
                if let on = singlePRToggleState(draft) {
                    Toggle(isOn: Binding(get: { on }, set: { model.setFeatureSinglePR(draft.id, $0) })) {
                        Text("Single PR", tableName: "SinglePR", bundle: .cherry).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                    }
                    .toggleStyle(.switch).controlSize(.small)
                    .disabled(draft.locked)
                    .help(singlePRExplanation())
                    .accessibilityHint(singlePRExplanation())
                    .padding(.horizontal, 10).padding(.vertical, 8)
                }
                Text(working ? String(localized: "Lines can be reopened once the interviewer has written.", table: "Feature", bundle: .cherry)
                     : String(localized: "Click a filled line to change it. The interviewer asks again only what it affects.", table: "Feature", bundle: .cherry))
                    .font(.system(size: 13)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 10).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 18).padding(.horizontal, 10)
            .frame(width: 360, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize) }
        .frame(width: 360)
        .clipShape(.rect(cornerRadius: 22))
        .transition(.opacity)
        .surface(22, id: "deliverable", in: lock, morph: true) // on the lock it seals into the pinned strip
    }

    private func line(_ field: DeliverableField) -> some View {
        let value = deliverableLine(draft.shownDeliverable(settings: model.projectBook.projects[draft.project]), field)
        let filled = !value.isEmpty
        return Button { reopen(field) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(fieldName(field)).font(.system(size: 13, weight: .medium)).foregroundStyle(filled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    if draft.deliverable.defaulted.contains(field) { Text("default", tableName: "Feature", bundle: .cherry).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.amber) }
                }
                if filled {
                    Text(value).font(.system(size: 14)).foregroundStyle(.primary)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let f = flying, f.field == field { // where the answer lands; InterviewStage draws it
                    Color.clear.frame(width: 120, height: 26).matchedGeometryEffect(id: "to", in: flight, isSource: true)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            // The line lights up when an answer lands in it: up in 0.1 s, held, gone in 0.55 s. Also with Reduce Motion: it is light, not motion.
            .keyframeAnimator(initialValue: 0.0, trigger: glows[field] ?? 0) { content, light in
                content.background(Color.white.opacity(light), in: .rect(cornerRadius: 10))
            } keyframes: { _ in
                KeyframeTrack {
                    LinearKeyframe(0.22, duration: 0.1)
                    LinearKeyframe(0.22, duration: 0.15)
                    LinearKeyframe(0.0, duration: 0.55)
                }
            }
        }
        .buttonStyle(SoftButton(radius: 10))
        .disabled(!filled || working || draft.locked)
        .animation(Motion.a(Motion.move, still), value: value)
        .accessibilityLabel(filled ? "\(fieldName(field)): \(value)" : String(localized: "\(fieldName(field)): not settled yet", table: "Feature", bundle: .cherry))
        .accessibilityHint(filled ? String(localized: "Reopens this line", table: "Feature", bundle: .cherry) : "")
    }
}

/// Nothing material is open: he names the feature and locks it from the bar, or adds one more thing (decisions 15 and 21).
private struct LockContent: View {
    let draft: FeatureDraft
    @Environment(AppModel.self) private var model
    @Environment(FlowUI.self) private var ui
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var more = ""

    var body: some View {
        @Bindable var ui = ui
        let proposal = model.lockProposals[draft.id] ?? draft.deliverable
        VStack(alignment: .leading, spacing: 16) {
            Text("Lock the deliverable?", tableName: "Feature", bundle: .cherry).font(.system(size: 26, weight: .semibold)).tracking(-0.4).accessibilityAddTraits(.isHeader)
            Text("The interviewer has nothing material left to ask. Once locked, research starts and a planner writes the cards from it.", tableName: "Feature", bundle: .cherry)
                .font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !proposal.promise.isEmpty { Text(proposal.promise).font(.system(size: 17, weight: .medium)).fixedSize(horizontal: false, vertical: true) }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(proposal.scenarios, id: \.id) { s in
                    Text(verbatim: "\(s.id)  \(s.text)").font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Feature name, on every card's Topic: line", tableName: "Feature", bundle: .cherry).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                TextField(String(localized: "Feature name", table: "Feature", bundle: .cherry), text: $ui.lockName)
                    .textFieldStyle(.plain).font(.system(size: 15))
                    .padding(.horizontal, 14).frame(height: 38)
                    .background(Color.black.opacity(0.45), in: .rect(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.3)) }
                    .frame(maxWidth: 360)
            }
            TextField(String(localized: "One more thing… (Return asks)", table: "Feature", bundle: .cherry), text: $more)
                .textFieldStyle(.plain).font(.system(size: 15))
                .padding(.horizontal, 16).frame(height: 40)
                .background(Color.black.opacity(0.45), in: .capsule)
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.3)) }
                .onSubmit { guard !more.trimmingCharacters(in: .whitespaces).isEmpty else { return }; model.oneMoreThing(draft.id, more); more = "" }
                .accessibilityLabel(String(localized: "One more thing for the interviewer", table: "Feature", bundle: .cherry))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(ui.lockDimmed ? 0.45 : 1)
        .animation(Motion.a(Motion.snap, still), value: ui.lockDimmed)
        .onAppear { if ui.lockName.isEmpty { ui.lockName = draft.deliverable.feature } }
    }
}

/// CF-211: a feature idea from the iPad that named no project. He picks one here, then the interview starts.
private struct IdeaProjectPicker: View {
    @Environment(AppModel.self) private var model
    let draft: FeatureDraft
    @State private var project = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(draft.project.isEmpty ? String(localized: "This idea came from your iPad without a project. Pick the project, then the interviewer starts.", table: "Feature", bundle: .cherry)
                 : String(localized: "This draft names \(draft.project), which is not a project on this board. Pick the project, then the interviewer starts.", table: "Feature", bundle: .cherry))
                .font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker(String(localized: "Project", table: "Feature", bundle: .cherry), selection: $project) { ForEach(model.projectsWithAdded, id: \.self) { Text($0).tag($0) } }
                .pickerStyle(.menu)
                .fixedSize()
            PaneButton(String(localized: "Start the interview", table: "Feature", bundle: .cherry), disabled: project.isEmpty) { model.pickFeatureProject(draft.id, project: project) }
        }
        .onAppear { if project.isEmpty { project = model.project ?? model.projectsWithAdded.first ?? "" } }
    }
}
