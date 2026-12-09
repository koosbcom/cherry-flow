import CherryCore
import SwiftUI

/// After the lock: the deliverable pinned on top, then research, the cards and the check while they run,
/// and the review once they are done. One click creates everything (decisions 16 and 17).
struct PlanReviewView: View {
    let draft: FeatureDraft
    let glass: Namespace.ID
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
            PinnedDeliverable(draft: draft, glass: glass)
            if let plan = draft.plan, draft.phase == .review || draft.phase == .created {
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

    /// Research, cards and check are running. What is known so far is shown as it comes.
    private var planning: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(working ? "Planning. This takes a few minutes; you can close the window, the draft is kept." : "Planning stopped. Try again above.")
                    .font(.system(size: 15)).foregroundStyle(Color.soft)
                if let research = draft.plan?.research, !research.isEmpty { ResearchNotes(notes: research) }
                if let cards = draft.plan?.cards, !cards.isEmpty {
                    Text("\(cards.count) cards drafted, being checked").font(.system(size: 14, weight: .semibold))
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func review(_ plan: FeaturePlan) -> some View {
        let problems = model.planProblems(draft)
        let blocking = blockingProblems(problems)
        return HStack(alignment: .top, spacing: 22) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let e = draft.estimate { EstimateRow(estimate: e) } else { Text("No estimate: there are no past cards to draw from yet.").font(.system(size: 13)).foregroundStyle(Color.soft) }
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
                            ForEach(plan.checkChanges, id: \.self) { Text("• \($0)").font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true) }
                        }
                    }
                    WaveBoard(plan: plan, estimate: draft.estimate, problems: problems, editing: $editing, flying: flying)
                    if !plan.research.isEmpty { ResearchNotes(notes: plan.research) }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            side(plan, blocking, warnings: problems.filter { !$0.blocking }).frame(width: 380)
        }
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
                    PaneButton("Ask the planner", disabled: working || draft.phase != .review || request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                        model.askForPlanChange(draft.id, request); request = ""
                    }
                    Text("The planner revises, the check runs again and the estimate updates.").font(.system(size: 12)).foregroundStyle(Color.soft)
                }
                let ready = problems.isEmpty && !unsaved && !working && draft.phase == .review
                Button { if plan.objections.isEmpty { create() } else { confirming = true } } label: {
                    Text(model.featureWork[draft.id] == "Creating the cards" ? "Creating…" : "Create feature")
                        .font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 22).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(CherryButton())
                .disabled(!ready) // only blocking problems or unsaved card text hold it back
                .opacity(ready ? 1 : 0.4)
                .accessibilityHint(!problems.isEmpty ? "Fix the problems first" : unsaved ? "Save or close the card you are editing first" : "Creates every card in To Do, then the deliverable")
                Text("All cards are created together in To Do, or none is.").font(.system(size: 12)).foregroundStyle(Color.soft)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .featureChrome(22)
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

/// The locked deliverable, one glass card. The panel of the interview morphs into it (same glass id).
private struct PinnedDeliverable: View {
    let draft: FeatureDraft
    let glass: Namespace.ID

    var body: some View {
        let d = draft.deliverable
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill").font(.system(size: 12)).foregroundStyle(Color.soft).accessibilityLabel("Locked")
                Text(d.name.isEmpty ? d.feature : d.name).font(.system(size: 17, weight: .semibold))
                if let runs = d.runsIn { Text(deliverableLine(DeliverableDraft(runsIn: runs), .runsIn)).font(.system(size: 12)).foregroundStyle(Color.soft) }
                Spacer()
            }
            if !d.promise.isEmpty { Text(d.promise).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true) }
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(d.scenarios, id: \.id) { s in Text("\(s.id)  \(s.text)").font(.system(size: 12)).foregroundStyle(Color.soft).lineLimit(2) }
                }
                if !d.outOfScope.isEmpty {
                    Text("Not: " + d.outOfScope.joined(separator: ", ")).font(.system(size: 12)).foregroundStyle(Color.soft).lineLimit(3)
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .featureChrome(20, id: "deliverable", in: glass)
    }
}

/// p50–p85, agent time and waiting for him, the sample size, and the critical path. The numbers count up once.
private struct EstimateRow: View {
    let estimate: FeatureEstimate
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var shown: Double = 0

    var body: some View {
        let e = estimate
        HStack(alignment: .firstTextBaseline, spacing: 26) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(hours(e.total.p50 * shown))–\(hours(e.total.p85 * shown)) h")
                    .font(.system(size: 30, weight: .semibold)).monospacedDigit()
                    .contentTransition(.numericText(value: shown))
                Text("p50–p85 of 10,000 runs").font(.system(size: 12)).foregroundStyle(Color.soft)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("\(hours(e.agents)) h agents, \(hours(e.you)) h waiting for you").font(.system(size: 14))
                Text(e.lowConfidence ? "Low confidence: \(e.sample) past cards" : "From \(e.sample) past cards").font(.system(size: 12)).foregroundStyle(e.lowConfidence ? Color.amber : Color.soft)
            }
            if !e.criticalPath.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.criticalPath.joined(separator: " → ")).font(.system(size: 14, weight: .medium))
                    Text("Critical path").font(.system(size: 12)).foregroundStyle(Color.soft)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .onAppear { count() }
        .onChange(of: estimate) { _, _ in count() }
    }

    private func count() {
        if still { shown = 1; return }
        shown = 0
        withAnimation(.easeOut(duration: 0.9)) { shown = 1 }
    }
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

/// Cards in waves, side by side, rollout last. They appear wave by wave and the dependency lines draw (decision 23).
private struct WaveBoard: View {
    let plan: FeaturePlan
    let estimate: FeatureEstimate?
    let problems: [PlanProblem]
    @Binding var editing: String?
    let flying: Bool
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var shownWaves = 0
    @State private var drawn: CGFloat = 0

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
                                PlanCard(card: card, range: estimate?.perCard[ref], problems: problems.filter { $0.card == ref && $0.blocking }.count, warnings: problems.filter { $0.card == ref && !$0.blocking }.map(\.message), on: editing == ref) { editing = ref }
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
                GeometryReader { g in lines(frames, in: g).trim(from: 0, to: drawn).stroke(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, lineCap: .round)) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .opacity(flying ? 0 : 1)
            }
        }
        .scrollIndicators(.never)
        .task(id: plan) { await appear(groups.count) }
    }

    private func lines(_ frames: [String: Anchor<CGRect>], in g: GeometryProxy) -> Path {
        var path = Path()
        for card in plan.cards {
            guard let to = frames[card.ref].map({ g[$0] }) else { continue }
            for dep in card.dependsOn {
                guard let from = frames[dep].map({ g[$0] }) else { continue } // existing cards have no box here
                let a = CGPoint(x: from.maxX, y: from.midY), b = CGPoint(x: to.minX, y: to.midY)
                path.move(to: a)
                path.addCurve(to: b, control1: CGPoint(x: a.x + 18, y: a.y), control2: CGPoint(x: b.x - 18, y: b.y))
            }
        }
        return path
    }

    private func appear(_ count: Int) async {
        if still { shownWaves = count; drawn = 1; return }
        shownWaves = 0; drawn = 0
        for w in 1...max(1, count) {
            withAnimation(.cherrySpring) { shownWaves = w }
            try? await Task.sleep(for: .milliseconds(160))
        }
        withAnimation(.easeInOut(duration: 0.7)) { drawn = 1 }
    }
}

/// One planned card. A plain fill, never glass (it is a row of the plan).
private struct PlanCard: View {
    let card: CardDraft
    let range: Range85?
    let problems: Int
    let warnings: [String]
    let on: Bool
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
                .font(.system(size: 12)).foregroundStyle(Color.soft)
                if !card.scenarios.isEmpty { Text(card.scenarios.joined(separator: " ")).font(.system(size: 11)).foregroundStyle(Color.soft) }
                ForEach(warnings, id: \.self) { Text($0).font(.system(size: 11)).foregroundStyle(Color.amber).lineLimit(2).multilineTextAlignment(.leading) }
            }
            .padding(.horizontal, 11).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay { if on { RoundedRectangle(cornerRadius: 13).strokeBorder(Color.white.opacity(0.8), lineWidth: 1.5) } }
        }
        .buttonStyle(SoftButton(radius: 13, base: card.isRollout ? 0.16 : 0.1))
        .accessibilityAddTraits(on ? .isSelected : [])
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
