import CherryCore
import SwiftUI

/// After the lock: the deliverable pinned on top as one line, then a checklist of the planning steps while they run, and the review
/// once they are done: the estimate, the waves as rows, the card being edited in the side panel (decisions 16 and 17, UI3 C4).
/// Create and the planner request are in the flow's action bar.
struct PlanReviewView: View {
    let draft: FeatureDraft
    let lock: Namespace.ID
    @Environment(AppModel.self) private var model
    @Environment(FlowUI.self) private var ui
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var checklistIn = false
    /// Whether the card panel shows. It is our own view beside the review, not SwiftUI's `.inspector`: AppKit's split view
    /// item collapse trapped during Create, from SwiftUI's own animation callback (CF-419).
    @State private var panelShown = false
    @State private var panelWidth: CGFloat = 420
    @State private var dragStart: CGFloat?
    /// Whether the waves and cards are unfolded (CF-588). Held here, not in the row, so it survives the review giving way to
    /// the checklist during a revision; tied to the draft id, so another plan opens folded. Never saved.
    @State private var expandedDraftID: String? = nil

    private var listOpen: Binding<Bool> {
        Binding(get: { expandedDraftID == draft.id }, set: { expandedDraftID = $0 ? draft.id : nil })
    }

    private func updateList() {
        listOpen.wrappedValue = planListExpanded(was: listOpen.wrappedValue, editing: ui.editing, creating: ui.creating)
    }

    private var reviewing: Bool { draft.plan != nil && (draft.phase == .review || draft.phase == .created) && !model.featureEstimating(draft.id) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                PinnedDeliverable(draft: draft, lock: lock)
                ZStack(alignment: .top) {
                    if let plan = draft.plan, reviewing {
                        review(plan).transition(.opacity)
                    } else if checklistIn || still {
                        planning.transition(still ? .opacity : .asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .move(edge: .top).combined(with: .opacity)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                // On the ZStack, not the container: the panel must not inherit these transactions (CF-418).
                .animation(Motion.a(Motion.move, still), value: reviewing)
                .animation(Motion.a(Motion.move, still), value: draft.phase)
            }
            .frame(maxWidth: .infinity)
            if panelShown {
                // The divider and its drag strip are drawn inside the panel's frame, so the editor's outside-click check
                // counts a press on either as inside and leaves the drag to them.
                panel.frame(width: panelWidth).frame(maxHeight: .infinity, alignment: .top)
                    .overlay(alignment: .leading) {
                        ZStack(alignment: .leading) {
                            resizeHandle
                            Rectangle().fill(.separator).frame(width: 1).allowsHitTesting(false)
                        }
                    }
                .transition(still ? .opacity : .move(edge: .trailing))
                .onAppear { ui.inspectorCollapsed = false; FlyProbe.inspector(shown: true) }
                .onDisappear { ui.inspectorCollapsed = true; FlyProbe.inspector(shown: false) }
            }
        }
        .onAppear {
            if let card = model.featureFocus[draft.id] { ui.open(card) }
            // The checklist comes up from below just after the deliverable has sealed (UI3 D1).
            Task {
                try? await Task.sleep(for: .milliseconds(180))
                withAnimation(Motion.a(Motion.move, still)) { checklistIn = true }
            }
        }
        .onChange(of: model.featureFocus[draft.id]) { _, card in if let card { ui.open(card) } }
        .onChange(of: ui.editing) { _, _ in ui.unsaved = false }
        .onChange(of: ui.editing) { _, _ in updateList() }
        .onChange(of: ui.creating) { _, _ in updateList() }
        // Another draft in the same view, from the notification too: it always starts folded.
        .onChange(of: draft.id) { _, _ in expandedDraftID = nil }
        .onDisappear { ui.inspectorCollapsed = true; expandedDraftID = nil }
        // Opens with the move animation; closes with none, so the panel is gone in the same update that closed it.
        .onChange(of: ui.editing != nil && reviewing, initial: true) { _, want in
            guard want != panelShown else { return }
            if want { withAnimation(Motion.a(Motion.move, still)) { panelShown = true } }
            else { withTransaction(Transaction(animation: nil)) { panelShown = false } }
        }
    }

    /// The card being edited, or a hint when none is.
    @ViewBuilder private var panel: some View {
        if let ref = ui.editing, let card = draft.plan?.cards.first(where: { $0.ref == ref }) {
            CardEditor(draft: draft, card: card, close: closeEditor).id(ref)
        } else {
            Text("Select a card to edit its text.", tableName: "Feature", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary).padding(20)
        }
    }

    /// A strip along the panel's left edge, over the divider, that drags the panel's width between 320 and 640 pt.
    private var resizeHandle: some View {
        Color.clear.frame(width: 8).contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { g in
                    let start = dragStart ?? panelWidth
                    dragStart = start
                    panelWidth = min(640, max(320, start - g.translation.width))
                }
                .onEnded { _ in dragStart = nil })
    }

    /// Closing the editor with changed text asks first.
    private func closeEditor() {
        if ui.unsaved { ui.askDiscard = true } else { ui.closeEditor() }
    }

    /// Research, cards, check and estimate as a live checklist; what is known so far below it.
    private var planning: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PlanChecklist(draft: draft)
                if let research = draft.plan?.research, !research.isEmpty {
                    ResearchNotes(notes: research).padding(20).frame(maxWidth: 720, alignment: .leading).contentPanel(18)
                }
                if let cards = draft.plan?.cards, !cards.isEmpty {
                    Text("\(cards.count) cards drafted", tableName: "Feature", bundle: .cherry).font(.system(size: 14, weight: .semibold)).padding(.horizontal, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func review(_ plan: FeaturePlan) -> some View {
        let problems = model.planProblems(draft)
        let landing = still ? 0 : lastLanding(waves(plan))
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                EstimateHeader(estimate: draft.estimate, after: landing)
                // CF-623: the infra diagram beside the user flow, or under it in a narrow window; either one alone when the other is missing.
                if plan.userFlow != nil || plan.infraDiagram != nil { FlowAndInfra(flow: plan.userFlow, infra: plan.infraDiagram) }
                if !plan.objections.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("The check still objects", tableName: "Feature", bundle: .cherry).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.amber)
                        ForEach(Array(plan.objections.enumerated()), id: \.offset) { _, f in
                            Button { ui.open(f.card) } label: {
                                Text(objectionLine(f)).font(.system(size: 13)).foregroundStyle(Color.amber)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                    .frame(minHeight: 24)
                            }
                            .buttonStyle(PlainButton()).disabled(f.card == nil)
                        }
                    }
                }
                if !plan.checkChanges.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("What the check changed", tableName: "Feature", bundle: .cherry).font(.system(size: 14, weight: .semibold))
                        ForEach(plan.checkChanges, id: \.self) { Text(verbatim: "• \($0)").font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    }
                }
                PlanList(summary: planListSummary(plan, problems: problems.count), expanded: listOpen) {
                    WaveBoard(plan: plan, estimate: draft.estimate, problems: problems, armed: ui.creating, settleAfter: landing)
                }
                if !plan.research.isEmpty { ResearchNotes(notes: plan.research) }
            }
            .padding(.horizontal, 6).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .modifier(UnclipWhenCardsLeave())
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("flow")) } action: { ui.boardFrame = $0 }
    }
}

/// When the last card of the first appearance has landed: the stagger of its wave and place, plus one Motion.move (UI3 D6, D7).
private func lastLanding(_ groups: [[String]]) -> Double {
    let lastWave = Double(min(max(groups.count - 1, 0), 5))
    let widest = groups.map(\.count).max() ?? 1
    let lastPlace = Double(min(max(widest - 1, 0), 5))
    return lastWave * 0.08 + lastPlace * 0.04 + 0.42
}

/// "• D3: the problem", for the list of objections.
private func objectionLine(_ f: RefuterVerdict.Finding) -> String {
    guard let card = f.card else { return "• " + f.problem }
    return "• \(card): \(f.problem)"
}

/// The estimate on top of the review. It counts up from zero once the cards are on the board, and from the old to the new
/// numbers after a revision.
private struct EstimateHeader: View {
    let estimate: FeatureEstimate?
    let after: Double
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var p50: Double = 0
    @State private var p85: Double = 0

    private func source(_ e: FeatureEstimate) -> String {
        let past = String(localized: "from \(e.sample) past cards", table: "Feature", bundle: .cherry)
        return " · " + past + (e.lowConfidence ? " · " + String(localized: "low confidence", table: "Feature", bundle: .cherry) : "")
    }

    private func detail(_ e: FeatureEstimate) -> String {
        let path = e.criticalPath.isEmpty ? "" : String(localized: " · critical path \(e.criticalPath.joined(separator: " → "))", table: "Feature", bundle: .cherry)
        return String(localized: "\(hours(e.agents)) h agents, \(hours(e.you)) h waiting for you\(path). A forecast from past cards, not a promise.", table: "Feature", bundle: .cherry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let e = estimate {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    CountingHours(p50: p50, p85: p85)
                    Text(source(e))
                }
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(e.lowConfidence ? Color.amber : Color.primary)
                Text(detail(e))
                    .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("No estimate: there are no past cards to draw from yet.", tableName: "Feature", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(estimate.map(estimateSentence) ?? "")
        .task {
            guard let e = estimate else { return }
            try? await Task.sleep(for: .seconds(after))
            withAnimation(Motion.a(.spring(duration: 0.9, bounce: 0), still)) { p50 = e.total.p50; p85 = e.total.p85 }
        }
        .onChange(of: estimate) { _, e in
            guard let e else { return }
            withAnimation(Motion.a(.spring(duration: 0.9, bounce: 0), still)) { p50 = e.total.p50; p85 = e.total.p85 }
        }
    }
}

/// "Likely 6.0 h · 85% sure by 9.0 h", drawn at every step of an animation so the numbers count.
struct CountingHours: View, Animatable {
    var p50: Double
    var p85: Double
    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(p50, p85) }
        set { p50 = newValue.first; p85 = newValue.second }
    }
    var body: some View {
        Text("Likely \(hours(p50)) h · 85% sure by \(hours(p85)) h", tableName: "Feature", bundle: .cherry).monospacedDigit()
    }
}

/// The locked deliverable as one line on glass: the lock, the name, the promise cut short. Click for all of it.
/// The interview's panel morphs into it (the same glass id); once created it says Planned.
private struct PinnedDeliverable: View {
    let draft: FeatureDraft
    let lock: Namespace.ID
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var sealed = false
    @State private var full = false

    var body: some View {
        let d = draft.shownDeliverable(settings: model.projectBook.projects[draft.project]), created = draft.phase == .created
        Button { full = true } label: {
            HStack(spacing: 10) {
                Image(systemName: !sealed ? "lock.open" : created ? "checkmark.seal.fill" : "lock.fill")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(.secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityLabel(created ? String(localized: "Planned", table: "Feature", bundle: .cherry) : String(localized: "Locked", table: "Feature", bundle: .cherry))
                Text(d.name.isEmpty ? d.feature : d.name).font(.system(size: 15, weight: .semibold)).lineLimit(1).layoutPriority(1)
                if created { Text("Planned", tableName: "Feature", bundle: .cherry).font(.system(size: 13, weight: .semibold)).transition(.opacity) }
                if !d.promise.isEmpty { Text(d.promise).font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail) }
                Spacer(minLength: 8)
                if let stages = d.stages { Text(shownStagesText(stages)).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize() }
                else if let runs = d.runsIn { Text(deliverableLine(DeliverableDraft(runsIn: runs), .runsIn)).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize() }
                // CF-294: the mode in words, never squeezed out; hidden when a locked draft has no field.
                if let mode = singlePRStripText(draft) { Text(mode).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize().layoutPriority(2) }
                Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(.horizontal, 18).frame(height: 46)
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
        }
        .buttonStyle(PlainButton(radius: 23))
        .surface(23, id: "deliverable", in: lock, morph: true)
        .help(String(localized: "The locked deliverable. Click to read all of it.", table: "Feature", bundle: .cherry))
        .accessibilityHint(String(localized: "Shows the whole deliverable", table: "Feature", bundle: .cherry))
        .popover(isPresented: $full, arrowEdge: .bottom) { whole(d).keepsOpenAcrossApps() }
        .animation(Motion.a(Motion.snap, still), value: created)
        .task {
            try? await Task.sleep(for: .milliseconds(still ? 0 : 300)) // while the panel seals into the strip
            withAnimation(Motion.a(Motion.snap, still)) { sealed = true }
        }
    }

    private func whole(_ d: DeliverableDraft) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(d.name.isEmpty ? d.feature : d.name).font(.system(size: 17, weight: .semibold))
                ForEach(DeliverableField.allCases.filter { $0 != .name }, id: \.self) { field in
                    let value = deliverableLine(d, field)
                    if !value.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(fieldName(field)).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                            Text(value).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                    }
                }
                // CF-276: the mode, and each repo's single PR once the created deliverable has one.
                if let on = d.singlePR {
                    SinglePRMode(on: on, links: model.book.deliverables.first { $0.project == draft.project && $0.feature == d.feature }?.singlePRs ?? [:])
                }
            }
            .padding(20)
            .frame(width: 460, alignment: .leading)
        }
        .frame(maxHeight: 560)
    }
}

/// Researching → writing the cards → checking (round n) → estimating, each pending, in progress with its time, done or failed.
/// Stop planning is in the action bar; the window may be closed, a notification says when the plan is ready.
private struct PlanChecklist: View {
    let draft: FeatureDraft
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var now = Date()

    var body: some View {
        let rows = model.planChecklist(draft)
        VStack(alignment: .leading, spacing: 14) {
            Text("Planning the cards", tableName: "Feature", bundle: .cherry).font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(rows, id: \.step) { row($0) }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .frame(maxWidth: 720, alignment: .leading)
        .contentPanel(20)
        .animation(Motion.a(Motion.snap, still), value: rows)
        // A one-second tick for the time on the active step; no animation loop.
        .task(id: rows.contains { $0.state == .active }) {
            while !Task.isCancelled, rows.contains(where: { $0.state == .active }) {
                try? await Task.sleep(for: .seconds(1))
                withAnimation(Motion.a(Motion.snap, still)) { now = Date() }
            }
        }
    }

    private func row(_ r: PlanStepRow) -> some View {
        HStack(spacing: 12) {
            mark(r.state).frame(width: 20, height: 20)
            Text(r.title).font(.system(size: 15, weight: r.state == .active ? .semibold : .regular))
                .foregroundStyle(r.state == .pending ? Color.secondary : r.state == .failed ? Color.amber : Color.primary)
            Spacer(minLength: 8)
            if r.state == .active, let since = model.featureStepSince[draft.id] {
                Text(elapsed(since, now)).font(.system(size: 13)).monospacedDigit().foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
        .accessibilityValue(stateWord(r.state))
    }

    /// One symbol that changes in place: circle, checkmark, warning. A spinner covers it while the step runs.
    private func mark(_ s: PlanStepRow.State) -> some View {
        Image(systemName: s == .done ? "checkmark.circle.fill" : s == .failed ? "exclamationmark.triangle.fill" : "circle")
            .font(.system(size: 16))
            .foregroundStyle(s == .failed ? Color.amber : s == .done ? Color.white : Color.secondary)
            .contentTransition(.symbolEffect(.replace))
            .opacity(s == .active ? 0 : 1)
            .overlay { if s == .active { Working() } }
    }

    private func stateWord(_ s: PlanStepRow.State) -> String {
        switch s {
        case .pending: String(localized: "Not started", table: "Feature", bundle: .cherry)
        case .active: String(localized: "In progress", table: "Feature", bundle: .cherry)
        case .done: String(localized: "Done", table: "Feature", bundle: .cherry)
        case .failed: String(localized: "Failed", table: "Feature", bundle: .cherry)
        }
    }
}

/// "0:42", "12:05": time on the step so far.
func elapsed(_ since: Date, _ now: Date) -> String {
    let s = max(0, Int(now.timeIntervalSince(since)))
    return "\(s / 60):\(String(format: "%02d", s % 60))"
}

func hours(_ t: TimeInterval) -> String {
    let h = t / 3600
    // Rounded as before (String(format:)); only the separator follows the app's language: 6.0 in English, 6,0 in pt-BR.
    guard h < 10 else { return "\(Int(h.rounded()))" }
    let text = String(format: "%.1f", h)
    return AppLanguage.current == .ptBR ? text.replacingOccurrences(of: ".", with: ",") : text
}

/// Where each card sits, for the dependency lines.
private struct CardFrames: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) { value.merge(nextValue()) { $1 } }
}

/// One dependency line, from the bottom of the card needed to the top of the card that needs it.
private struct DependencyLine: Shape, Identifiable {
    let id: String
    let from: CGPoint
    let to: CGPoint
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let bend = max(18, (to.y - from.y) / 2)
        p.move(to: from)
        p.addCurve(to: to, control1: CGPoint(x: from.x, y: from.y + bend), control2: CGPoint(x: to.x, y: to.y - bend))
        return p
    }
}

/// The waves and cards folded into one row, "3 waves, 7 cards ›", that opens with a click (CF-588). It starts folded each
/// time the plan opens and is never saved. Editing a card or pressing Create opens it, so the board's card frames exist; from
/// Create until the flow closes it can't be folded, so the cards stay on the board to fly from.
private struct PlanList<Board: View>: View {
    let summary: (waves: Int, cards: Int, problems: Int)
    @Binding var expanded: Bool
    @ViewBuilder let board: () -> Board
    @Environment(FlowUI.self) private var ui
    @Environment(\.accessibilityReduceMotion) private var still

    /// Create runs from the press until the flow closes: folding then would take away the cards that fly to the pill.
    private var pinned: Bool { expanded && (ui.createLocked || ui.creating) }

    private var counts: String {
        let waves = String(localized: "\(summary.waves) waves", table: "Feature", bundle: .cherry)
        let cards = String(localized: "\(summary.cards) cards", table: "Feature", bundle: .cherry)
        return waves + ", " + cards
    }

    private var problems: String { String(localized: "\(summary.problems) problems", table: "Feature", bundle: .cherry) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { withAnimation(Motion.a(Motion.snap, still)) { expanded.toggle() } } label: {
                HStack(spacing: 8) {
                    Text(verbatim: counts).foregroundStyle(.primary)
                    if summary.problems > 0 { Text(verbatim: "· " + problems).foregroundStyle(Color.amber) }
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0)).accessibilityHidden(true)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 14, weight: .semibold))
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(PlainButton())
            .disabled(pinned)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(summary.problems > 0 ? counts + ", " + problems : counts)
            .accessibilityValue(expanded ? String(localized: "expanded", table: "Feature", bundle: .cherry) : String(localized: "collapsed", table: "Feature", bundle: .cherry))
            .accessibilityAddTraits(.isButton)
            if expanded { board() }
        }
    }
}

/// Cards in waves, top to bottom, each wave a row of cards side by side, rollout last (decision 16). One scroll direction.
/// They appear wave by wave the first time only; after a revision cards come and go one by one. Lines are drawn only for the
/// hovered or selected card, and the cards it has nothing to do with dim.
private struct WaveBoard: View {
    let plan: FeaturePlan
    let estimate: FeatureEstimate?
    let problems: [PlanProblem]
    /// Create was pressed: the cards start tracking where they are, so they can fly from there.
    let armed: Bool
    /// When the first appearance has landed; no dependency lines (and no anchor preferences) before that.
    let settleAfter: Double
    @Environment(FlowUI.self) private var ui
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var appeared = false
    @State private var settled = false
    @State private var hovered: String?

    private var focus: String? { !armed && settled ? hovered ?? ui.editing : nil }

    var body: some View {
        let _ = FlyProbe.tally("board")
        let groups = waves(plan)
        let byRef = Dictionary(plan.cards.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        let near = related(focus)
        VStack(alignment: .leading, spacing: 22) {
            ForEach(Array(groups.enumerated()), id: \.offset) { w, refs in
                VStack(alignment: .leading, spacing: 10) {
                    Text(waveTitle(w, count: refs.count)).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 12)], alignment: .leading, spacing: 12) {
                        ForEach(Array(refs.enumerated()), id: \.element) { i, ref in
                            if let card = byRef[ref] {
                                PlanCard(card: card, range: estimate?.perCard[ref], problems: problems.filter { $0.card == ref && $0.blocking }.count,
                                         warnings: problems.filter { $0.card == ref && !$0.blocking }.map(\.message), on: ui.editing == ref, hovered: $hovered) { ui.open(ref) }
                                    .anchorPreference(key: CardFrames.self, value: .bounds) { focus == nil ? [:] : [ref: $0] }
                                    .opacity(focus == nil || near.contains(ref) ? 1 : 0.55)
                                    .animation(Motion.a(Motion.snap, still), value: focus)
                                    .opacity(appeared ? 1 : 0)
                                    .offset(y: appeared || still ? 0 : 12)
                                    .animation(Motion.a(Motion.move, still).delay(still ? 0 : Double(min(w, 5)) * 0.08 + Double(min(i, 5)) * 0.04), value: appeared)
                                    .modifier(FlyToPill(ref: ref, armed: armed, still: still))
                                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                            }
                        }
                    }
                }
            }
        }
        .animation(Motion.a(Motion.move, still), value: plan.cards.map(\.ref))
        .overlayPreferenceValue(CardFrames.self) { frames in
            GeometryReader { g in
                ForEach(lines(frames, in: g)) { line in
                    line.stroke(Color.white.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, lineCap: .round)).transition(.opacity)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .animation(Motion.a(Motion.snap, still), value: focus)
        }
        .onAppear { DispatchQueue.main.async { appeared = true } }
        .task {
            try? await Task.sleep(for: .seconds(settleAfter))
            settled = true
        }
    }

    private func waveTitle(_ w: Int, count: Int) -> String {
        let name = w == 0 ? String(localized: "Starts first", table: "Feature", bundle: .cherry) : String(localized: "Wave \(w + 1)", table: "Feature", bundle: .cherry)
        return count > 1 ? String(localized: "\(name) · \(count) side by side", table: "Feature", bundle: .cherry) : name
    }

    /// The focused card, what it needs and what needs it.
    private func related(_ focus: String?) -> Set<String> {
        guard let focus else { return [] }
        var out: Set<String> = [focus]
        if let card = plan.cards.first(where: { $0.ref == focus }) { out.formUnion(card.dependsOn) }
        for c in plan.cards where c.dependsOn.contains(focus) { out.insert(c.ref) }
        return out
    }

    /// The edges into and out of the focused card. None when nothing is hovered or selected.
    private func lines(_ frames: [String: Anchor<CGRect>], in g: GeometryProxy) -> [DependencyLine] {
        guard let focus else { return [] }
        var out: [DependencyLine] = []
        for card in plan.cards {
            guard let to = frames[card.ref].map({ g[$0] }) else { continue }
            for dep in card.dependsOn where card.ref == focus || dep == focus {
                guard let from = frames[dep].map({ g[$0] }) else { continue } // existing cards have no box here
                out.append(DependencyLine(id: "\(dep)→\(card.ref)", from: CGPoint(x: from.midX, y: from.maxY), to: CGPoint(x: to.midX, y: to.minY)))
            }
        }
        return out
    }
}

/// The review stays clipped while the cards are saved, and lets them out only when they leave for the pill. A modifier of its
/// own reads `launch`, so letting them out does not redraw the board (CF-335).
private struct UnclipWhenCardsLeave: ViewModifier {
    @Environment(FlowUI.self) private var ui
    func body(content: Content) -> some View { content.scrollClipDisabled(ui.launch != nil) }
}

/// After Create a card shrinks and flies into the "in To Do" pill: scale, offset and opacity only, so nothing is laid out again
/// while it moves. Every card gets the same change at once and leaves after its own delay. A card that is not on screen only
/// fades, and with Reduce Motion every card is simply gone, with no animation (CF-335).
/// It reads the flight from `FlowUI` itself, so only these modifiers redraw when the cards leave, not the board.
private struct FlyToPill: ViewModifier {
    let ref: String
    /// Only once Create was pressed does a card follow where it is: no geometry work while the board scrolls or animates in.
    let armed: Bool
    let still: Bool
    @Environment(FlowUI.self) private var ui
    @State private var frame: CGRect = .zero

    func body(content: Content) -> some View {
        let launch = ui.launch, delay = ui.create?.flight.delay(ref) ?? 0
        let gone = launch != nil
        let fly = !still && frame != .zero && launch.map { $0.target != .zero && frame.intersects($0.viewport) } == true
        let to = launch?.target ?? .zero
        content
            .onGeometryChange(for: CGRect.self) { armed && !gone ? $0.frame(in: .named("flow")) : .zero } action: { new in
                if new != .zero { frame = new }
            }
            .scaleEffect(fly ? 0.25 : 1)
            .offset(fly ? CGSize(width: to.x - frame.midX, height: to.y - frame.midY) : .zero)
            .opacity(gone ? 0 : 1)
            .animation(still ? nil : (fly ? Motion.land : Motion.snap).delay(delay), value: gone)
    }
}

/// One planned card. A solid raised surface, never glass (it is content).
private struct PlanCard: View {
    let card: CardDraft
    let range: Range85?
    let problems: Int
    let warnings: [String]
    let on: Bool
    @Binding var hovered: String?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text(card.ref).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                    if card.isEndToEnd { tag(String(localized: "end-to-end", table: "Feature", bundle: .cherry)) }
                    if card.isRollout { tag(String(localized: "rollout", table: "Feature", bundle: .cherry)) }
                    Spacer(minLength: 2)
                    if problems > 0 { Text("\(problems)").font(.system(size: 11, weight: .bold)).foregroundStyle(.black).padding(.horizontal, 6).background(Color.amber, in: .capsule).accessibilityLabel(String(localized: "\(problems) problems", table: "Feature", bundle: .cherry)) }
                }
                Text(card.title).font(.system(size: 14)).lineLimit(3).multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    Text(card.repo).lineLimit(1)
                    Spacer(minLength: 4)
                    if let range { Text("\(hours(range.p50))–\(hours(range.p85)) h", tableName: "Feature", bundle: .cherry).monospacedDigit() }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                if !card.dependsOn.isEmpty { Text(String(localized: "needs \(card.dependsOn.joined(separator: ", "))", table: "Feature", bundle: .cherry)).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary) }
                if !card.scenarios.isEmpty { Text(card.scenarios.joined(separator: " ")).font(.system(size: 12)).foregroundStyle(.secondary) }
                ForEach(warnings, id: \.self) { Text($0).font(.system(size: 12)).foregroundStyle(Color.amber).lineLimit(2).multilineTextAlignment(.leading) }
            }
            .padding(.horizontal, 11).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(Color.white.opacity(on ? 0.8 : 0.1), lineWidth: on ? 1.5 : 1) }
        }
        .buttonStyle(SoftButton(radius: 13))
        .background(Color(white: card.isRollout ? 0.17 : 0.13), in: .rect(cornerRadius: 13))
        .onHover { inside in
            if inside { hovered = card.ref } else if hovered == card.ref { hovered = nil }
        }
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityHint(card.dependsOn.isEmpty ? String(localized: "Opens its text", table: "Feature", bundle: .cherry) : String(localized: "Needs \(card.dependsOn.joined(separator: ", ")). Opens its text", table: "Feature", bundle: .cherry))
    }

    private func tag(_ s: String) -> some View {
        Text(s).font(.system(size: 11, weight: .semibold)).padding(.horizontal, 5).padding(.vertical, 1).background(Color.white.opacity(0.18), in: .capsule)
    }
}

/// Edits one card's text in place, with the store's To Do checks live as he types. In the inspector; Esc with changed text asks first.
private struct CardEditor: View {
    let draft: FeatureDraft
    let card: CardDraft
    let close: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(FlowUI.self) private var ui
    @State private var text = ""

    var body: some View {
        let live = liveProblems
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: "\(card.ref)  \(card.title)").font(.system(size: 15, weight: .semibold)).lineLimit(2).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 12, weight: .bold)) }
                    .buttonStyle(IconButton(size: 26))
                    .help(String(localized: "Close the card (Esc)", table: "Feature", bundle: .cherry))
                    .accessibilityLabel(String(localized: "Close the card", table: "Feature", bundle: .cherry))
            }
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .frame(maxHeight: .infinity)
                .scrollContentBackground(.hidden).padding(8)
                .background(Color.black.opacity(0.45), in: .rect(cornerRadius: 10))
                .accessibilityLabel(String(localized: "Text of \(card.ref)", table: "Feature", bundle: .cherry))
            HStack {
                Text("\(text.utf16.count) of 8,000", tableName: "Feature", bundle: .cherry).font(.system(size: 12)).monospacedDigit().foregroundStyle(text.utf16.count > 8000 ? Color.amber : Color.secondary)
                Spacer()
            }
            ForEach(Array(live.enumerated()), id: \.offset) { _, p in
                VStack(alignment: .leading, spacing: 4) {
                    Text(p.message).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                    if let fix = p.fix {
                        Text(fix.how).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        PlanFixButton(draft: draft, fix: fix, request: fix.request, held: text != card.desc) // CF-421
                    }
                }
            }
            HStack {
                PaneButton(String(localized: "Close", table: "Common", bundle: .cherry), action: close)
                Spacer()
                PaneButton(String(localized: "Save the text", table: "Feature", bundle: .cherry), disabled: text == card.desc || model.featureWork[draft.id] != nil || draft.phase != .review) {
                    model.editFeatureCard(draft.id, ref: card.ref, desc: text); ui.unsaved = false; ui.closeEditor()
                }
                .keyboardShortcut("s", modifiers: .command)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dismissOnOutsideClick(
            id: "card-editor",
            isPresented: { ui.editing == card.ref && model.featureOpen },
            kind: .overlay,
            zOrder: PanelLayer.inspector,
            canDismiss: { !ui.overCreate }, // a click on Create opens its explanation instead (CF-421 F4)
            dismiss: close
        )
        .onAppear { text = card.desc }
        .onChange(of: text) { _, now in ui.unsaved = now != card.desc }
        .onExitCommand(perform: close)
    }

    private var liveProblems: [PlanProblem] {
        guard var plan = draft.plan, let i = plan.cards.firstIndex(where: { $0.ref == card.ref }) else { return [] }
        plan.cards[i].desc = text
        return model.planProblems(draft, plan: plan).filter { $0.card == card.ref }
    }
}

/// Findings of the research thread, with their sources (decision 7).
private struct ResearchNotes: View {
    let notes: [ResearchNote]
    @State private var open = false
    var body: some View {
        DisclosureGroup(String(localized: "Research, \(notes.count) notes", table: "Feature", bundle: .cherry), isExpanded: $open) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(notes.enumerated()), id: \.offset) { _, n in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(n.text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        if let s = n.source { Text(s).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                }
            }
            .padding(.top, 6)
        }
        .font(.system(size: 14, weight: .semibold))
    }
}
