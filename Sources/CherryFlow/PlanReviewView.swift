import CherryCore
import SwiftUI

/// After the lock: the deliverable pinned on top, then a checklist of the planning steps while they run,
/// and the review once they are done, with the estimate and Create in a pinned footer (decisions 16 and 17).
struct PlanReviewView: View {
    let draft: FeatureDraft
    let lock: Namespace.ID
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var editing: String?
    @State private var unsaved = false
    @State private var request = ""
    @State private var flying = false
    @State private var confirming = false

    private var working: Bool { model.featureWork[draft.id] != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PinnedDeliverable(draft: draft, lock: lock)
            if let plan = draft.plan, draft.phase == .review || draft.phase == .created, !model.featureEstimating(draft.id) {
                review(plan)
            } else {
                planning
            }
        }
        .onAppear { editing = model.featureFocus[draft.id] ?? editing }
        .onChange(of: model.featureFocus[draft.id]) { _, card in if let card { editing = card } }
        .onChange(of: editing) { _, _ in unsaved = false }
        .confirmationDialog("The check still objects. Create anyway?", isPresented: $confirming) {
            Button("Create anyway") { create() }
        } message: {
            Text("The refuter still found problems after two rounds of fixes. They are listed under \"The check still objects\".")
        }
    }

    /// Research, cards, check and estimate as a live checklist; what is known so far below it.
    private var planning: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PlanChecklist(draft: draft)
                // Files added now reach the planner when it starts and every check; later ones go with the next request.
                FeatureFilesBox(draft: draft).padding(.horizontal, 24).padding(.vertical, 16).frame(maxWidth: 720, alignment: .leading).contentPanel(18)
                if let research = draft.plan?.research, !research.isEmpty {
                    ResearchNotes(notes: research).padding(20).frame(maxWidth: 720, alignment: .leading).contentPanel(18)
                }
                if let cards = draft.plan?.cards, !cards.isEmpty {
                    Text("\(cards.count) cards drafted").font(.system(size: 14, weight: .semibold)).padding(.horizontal, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func review(_ plan: FeaturePlan) -> some View {
        let problems = model.planProblems(draft)
        let blocking = blockingProblems(problems)
        return HStack(alignment: .top, spacing: 22) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !plan.objections.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("The check still objects").font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.amber)
                            ForEach(Array(plan.objections.enumerated()), id: \.offset) { _, f in
                                Button { editing = f.card } label: {
                                    Text("• " + (f.card.map { "\($0): " } ?? "") + f.problem).font(.system(size: 13)).foregroundStyle(Color.amber)
                                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                }
                                .buttonStyle(.plain).disabled(f.card == nil)
                            }
                        }
                    }
                    if !plan.checkChanges.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("What the check changed").font(.system(size: 14, weight: .semibold))
                            ForEach(plan.checkChanges, id: \.self) { Text("• \($0)").font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        }
                    }
                    WaveBoard(plan: plan, estimate: draft.estimate, problems: problems, editing: $editing, flying: flying)
                    if !plan.research.isEmpty { ResearchNotes(notes: plan.research) }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollEdgeEffectStyle(.hard, for: .top)
            .safeAreaBar(edge: .bottom) { footer(plan, ready: blocking.isEmpty && !unsaved && !working && draft.phase == .review, blocking: blocking) }
            .contentPanel(22)
            .clipShape(.rect(cornerRadius: 22))
            side(plan, blocking, warnings: problems.filter { !$0.blocking }).frame(width: 380)
        }
    }

    /// Pinned under the plan: the estimate in words, and Create, the one prominent button here.
    private func footer(_ plan: FeaturePlan, ready: Bool, blocking: [PlanProblem]) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                if let e = draft.estimate {
                    Text(estimateSentence(e)).font(.system(size: 16, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(e.lowConfidence ? Color.amber : Color.primary)
                        .help("\(hours(e.agents)) h agents, \(hours(e.you)) h waiting for you" + (e.criticalPath.isEmpty ? "" : ". Critical path \(e.criticalPath.joined(separator: " → "))"))
                    Text("A forecast from past cards, not a promise.").font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    Text("No estimate: there are no past cards to draw from yet.").font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            Button("Back to the deliverable") { model.backToDeliverable(draft.id) }
                .buttonStyle(.glass).controlSize(.large)
                .disabled(working || draft.phase != .review)
                .help("Opens the deliverable again. This plan and its estimate are dropped; locking again plans afresh.")
            Button { if plan.objections.isEmpty { create() } else { confirming = true } } label: {
                Text(model.featureWork[draft.id] == "Creating the cards" ? "Creating…" : "Create feature").font(.system(size: 15, weight: .semibold)).padding(.horizontal, 8)
            }
            .buttonStyle(.glassProminent).tint(Color.cherry).controlSize(.large)
            .disabled(!ready) // only blocking problems or unsaved card text hold it back
            .help("All cards are created together in To Do, or none is.")
            .accessibilityHint(!blocking.isEmpty ? "Fix the problems first" : unsaved ? "Save or close the card you are editing first" : "Creates every card in To Do, then the deliverable")
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
    }

    private func side(_ plan: FeaturePlan, _ problems: [PlanProblem], warnings: [PlanProblem]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let ref = editing, let card = plan.cards.first(where: { $0.ref == ref }) {
                    CardEditor(draft: draft, card: card, unsaved: $unsaved) { editing = nil }.id(ref)
                }
                if !problems.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(problems.count == 1 ? "1 thing to fix before creating" : "\(problems.count) things to fix before creating").font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.amber)
                        ForEach(Array(problems.enumerated()), id: \.offset) { _, p in
                            Button { editing = p.card } label: {
                                Text((p.card.map { "\($0): " } ?? "") + p.message).font(.system(size: 13)).foregroundStyle(Color.amber)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            }
                            .buttonStyle(.plain).disabled(p.card == nil)
                        }
                    }
                }
                if !warnings.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(warnings.enumerated()), id: \.offset) { _, p in
                            Button { editing = p.card } label: {
                                Text((p.card.map { "\($0): " } ?? "") + p.message).font(.system(size: 13)).foregroundStyle(Color.amber)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            }
                            .buttonStyle(.plain).disabled(p.card == nil)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Ask for changes").font(.system(size: 14, weight: .semibold))
                    TextField("e.g. split D2, the API and the screen are two PRs", text: $request, axis: .vertical)
                        .lineLimit(2...5).textFieldStyle(.roundedBorder)
                    let waiting = model.filesWaitingForPlanner(draft), typed = !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if !waiting.isEmpty && !typed {
                        // He attached something without asking for anything: one click sends it with a default request.
                        PaneButton(waiting.count == 1 ? "Ask the planner to use it" : "Ask the planner to use them", disabled: working || draft.phase != .review) {
                            model.askPlannerToUseFiles(draft.id)
                        }
                        .help("Sends \(waiting.map(\.name).joined(separator: ", ")) to the planner, asking it to use the documents where they matter")
                    } else {
                        PaneButton("Ask the planner", disabled: working || draft.phase != .review || !typed) {
                            model.askForPlanChange(draft.id, request); request = ""
                        }
                    }
                    Text(waiting.isEmpty ? "The planner revises, the check runs again and the estimate updates."
                         : "\(waiting.map(\.name).joined(separator: ", ")) \(waiting.count == 1 ? "goes" : "go") to the planner with your next request.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                FeatureFilesBox(draft: draft)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .contentPanel(22)
    }

    /// On success the cards fly toward To Do, then the deliverable shows as Planned.
    private func create() {
        editing = nil
        Task {
            guard await model.createFeature(draft.id) else { return }
            if still { flying = true } else { withAnimation { flying = true } }
            try? await Task.sleep(for: .milliseconds(still ? 200 : 900))
            model.showCreatedFeature()
        }
    }
}

/// The locked deliverable on a solid panel. The interview's panel moves up into it (same matched geometry id).
private struct PinnedDeliverable: View {
    let draft: FeatureDraft
    let lock: Namespace.ID

    var body: some View {
        let d = draft.deliverable
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill").font(.system(size: 12)).foregroundStyle(.secondary).accessibilityLabel("Locked")
                Text(d.name.isEmpty ? d.feature : d.name).font(.system(size: 17, weight: .semibold))
                if let runs = d.runsIn { Text(deliverableLine(DeliverableDraft(runsIn: runs), .runsIn)).font(.system(size: 12)).foregroundStyle(.secondary) }
                Spacer()
            }
            if !d.promise.isEmpty { Text(d.promise).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true) }
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(d.scenarios, id: \.id) { s in Text("\(s.id)  \(s.text)").font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2) }
                }
                if !d.outOfScope.isEmpty {
                    Text("Not: " + d.outOfScope.joined(separator: ", ")).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(3)
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentPanel(20)
        .matchedGeometryEffect(id: "deliverable", in: lock)
    }
}

/// Researching → writing the cards → checking (round n) → estimating, each pending, in progress with its time, done or failed.
/// Cancel stops waiting and keeps the draft; the window may be closed, a notification says when the plan is ready.
private struct PlanChecklist: View {
    let draft: FeatureDraft
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let rows = model.planChecklist(draft)
        VStack(alignment: .leading, spacing: 14) {
            Text("Planning the cards").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(rows, id: \.step) { row($0) }
            }
            HStack(spacing: 14) {
                if model.canCancelFeatureWork(draft.id) {
                    Button("Cancel") { model.cancelFeatureWork(draft.id) }
                        .buttonStyle(.glass)
                        .help("Stops waiting. The draft is kept; Try again starts this step again.")
                }
                Text("You can close this window; Cherry Flow tells you when the plan is ready.").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .frame(maxWidth: 720, alignment: .leading)
        .contentPanel(20)
        .animation(still ? nil : .cherrySpring, value: rows)
    }

    private func row(_ r: PlanStepRow) -> some View {
        HStack(spacing: 12) {
            mark(r.state).frame(width: 20, height: 20)
            Text(r.title).font(.system(size: 15, weight: r.state == .active ? .semibold : .regular))
                .foregroundStyle(r.state == .pending ? Color.secondary : r.state == .failed ? Color.amber : Color.primary)
            Spacer(minLength: 8)
            if r.state == .active, let since = model.featureStepSince[draft.id] {
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    Text(elapsed(since, t.date)).font(.system(size: 13)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
        .accessibilityValue(stateWord(r.state))
    }

    @ViewBuilder private func mark(_ s: PlanStepRow.State) -> some View {
        switch s {
        case .pending: Image(systemName: "circle").font(.system(size: 15)).foregroundStyle(.tertiary)
        case .active: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: 17)).foregroundStyle(.white)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 15)).foregroundStyle(Color.amber)
        }
    }

    private func stateWord(_ s: PlanStepRow.State) -> String {
        switch s {
        case .pending: "Not started"
        case .active: "In progress"
        case .done: "Done"
        case .failed: "Failed"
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
    return h < 10 ? String(format: "%.1f", h) : "\(Int(h.rounded()))"
}

/// Where each card sits, for the dependency lines.
private struct CardFrames: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) { value.merge(nextValue()) { $1 } }
}

/// Cards in waves, side by side, rollout last. They appear wave by wave (decision 23). Each card says what it needs in words;
/// lines are drawn only for the hovered or selected card, its incoming and outgoing edges, so the board never turns into spaghetti.
private struct WaveBoard: View {
    let plan: FeaturePlan
    let estimate: FeatureEstimate?
    let problems: [PlanProblem]
    @Binding var editing: String?
    let flying: Bool
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var shownWaves = 0
    @State private var drawn: CGFloat = 0
    @State private var hovered: String?

    private var focus: String? { hovered ?? editing }

    var body: some View {
        let groups = waves(plan)
        let byRef = Dictionary(plan.cards.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 34) {
                ForEach(Array(groups.enumerated()), id: \.offset) { w, refs in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(w == 0 ? "Starts first" : "Wave \(w + 1)").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.soft)
                        ForEach(refs, id: \.self) { ref in
                            if let card = byRef[ref] {
                                PlanCard(card: card, range: estimate?.perCard[ref], problems: problems.filter { $0.card == ref && $0.blocking }.count, warnings: problems.filter { $0.card == ref && !$0.blocking }.map(\.message), on: editing == ref, hovered: $hovered) { editing = ref }
                                    .anchorPreference(key: CardFrames.self, value: .bounds) { [ref: $0] }
                                    .offset(flying && !still ? CGSize(width: -420, height: -360) : .zero)
                                    .scaleEffect(flying && !still ? 0.5 : 1)
                                    .opacity(flying ? 0 : 1)
                                    .animation(still ? nil : .easeIn(duration: 0.45).delay(Double(w) * 0.08), value: flying)
                            }
                        }
                    }
                    .frame(width: 250, alignment: .leading)
                    .opacity(w < shownWaves ? 1 : 0)
                    .offset(y: w < shownWaves || still ? 0 : 14)
                }
            }
            .padding(.vertical, 6)
            .overlayPreferenceValue(CardFrames.self) { frames in
                GeometryReader { g in lines(frames, in: g).trim(from: 0, to: drawn).stroke(Color.white.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, lineCap: .round)) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .opacity(flying ? 0 : 1)
            }
        }
        .scrollIndicators(.never)
        .task(id: plan) { await appear(groups.count) }
        .onChange(of: focus) { _, _ in draw() }
    }

    /// The edges into and out of the focused card. None when nothing is hovered or selected.
    private func lines(_ frames: [String: Anchor<CGRect>], in g: GeometryProxy) -> Path {
        var path = Path()
        guard let focus else { return path }
        for card in plan.cards {
            guard let to = frames[card.ref].map({ g[$0] }) else { continue }
            for dep in card.dependsOn where card.ref == focus || dep == focus {
                guard let from = frames[dep].map({ g[$0] }) else { continue } // existing cards have no box here
                let a = CGPoint(x: from.maxX, y: from.midY), b = CGPoint(x: to.minX, y: to.midY)
                path.move(to: a)
                path.addCurve(to: b, control1: CGPoint(x: a.x + 18, y: a.y), control2: CGPoint(x: b.x - 18, y: b.y))
            }
        }
        return path
    }

    private func appear(_ count: Int) async {
        if still { shownWaves = count; return }
        shownWaves = 0
        for w in 1...max(1, count) {
            withAnimation(.cherrySpring) { shownWaves = w }
            try? await Task.sleep(for: .milliseconds(160))
        }
    }

    /// The focused card's lines draw themselves out from their start.
    private func draw() {
        if still { drawn = 1; return }
        drawn = 0
        withAnimation(.easeOut(duration: 0.35)) { drawn = 1 }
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
                    if card.isEndToEnd { tag("end-to-end") }
                    if card.isRollout { tag("rollout") }
                    Spacer(minLength: 2)
                    if problems > 0 { Text("\(problems)").font(.system(size: 11, weight: .bold)).foregroundStyle(.black).padding(.horizontal, 6).background(Color.amber, in: .capsule).accessibilityLabel("\(problems) problems") }
                }
                Text(card.title).font(.system(size: 14)).lineLimit(3).multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    Text(card.repo).lineLimit(1)
                    Spacer(minLength: 4)
                    if let range { Text("\(hours(range.p50))–\(hours(range.p85)) h").monospacedDigit() }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                if !card.dependsOn.isEmpty { Text("needs " + card.dependsOn.joined(separator: ", ")).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary) }
                if !card.scenarios.isEmpty { Text(card.scenarios.joined(separator: " ")).font(.system(size: 11)).foregroundStyle(.secondary) }
                ForEach(warnings, id: \.self) { Text($0).font(.system(size: 11)).foregroundStyle(Color.amber).lineLimit(2).multilineTextAlignment(.leading) }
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
        .accessibilityHint(card.dependsOn.isEmpty ? "" : "Needs \(card.dependsOn.joined(separator: ", "))")
    }

    private func tag(_ s: String) -> some View {
        Text(s).font(.system(size: 10, weight: .semibold)).padding(.horizontal, 5).padding(.vertical, 1).background(Color.white.opacity(0.18), in: .capsule)
    }
}

/// Edits one card's text in place, with the store's To Do checks live as he types.
private struct CardEditor: View {
    let draft: FeatureDraft
    let card: CardDraft
    @Binding var unsaved: Bool
    let close: () -> Void
    @Environment(AppModel.self) private var model
    @State private var text = ""

    var body: some View {
        let live = liveProblems
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(card.ref)  \(card.title)").font(.system(size: 14, weight: .semibold)).lineLimit(2)
                Spacer()
            }
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced)).frame(minHeight: 260)
                .scrollContentBackground(.hidden).padding(6)
                .background(Color.black.opacity(0.42), in: .rect(cornerRadius: 10))
                .accessibilityLabel("Text of \(card.ref)")
            HStack {
                Text("\(text.utf16.count) of 8,000").font(.system(size: 11)).monospacedDigit().foregroundStyle(text.utf16.count > 8000 ? Color.amber : Color.soft)
                Spacer()
            }
            ForEach(Array(live.enumerated()), id: \.offset) { _, p in Text(p.message).font(.system(size: 12)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            HStack {
                PaneButton("Close", action: close)
                Spacer()
                PaneButton("Save the text", disabled: text == card.desc || model.featureWork[draft.id] != nil || draft.phase != .review) {
                    model.editFeatureCard(draft.id, ref: card.ref, desc: text); close()
                }
            }
        }
        .onAppear { text = card.desc }
        .onChange(of: text) { _, now in unsaved = now != card.desc }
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
        DisclosureGroup("Research, \(notes.count) \(notes.count == 1 ? "note" : "notes")", isExpanded: $open) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(notes.enumerated()), id: \.offset) { _, n in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(n.text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        if let s = n.source { Text(s).font(.system(size: 11)).foregroundStyle(Color.soft).textSelection(.enabled) }
                    }
                }
            }
            .padding(.top, 6)
        }
        .font(.system(size: 14, weight: .semibold))
    }
}
