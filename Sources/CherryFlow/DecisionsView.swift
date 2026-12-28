import CherryCore
import SwiftUI

struct DecisionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("Decisions", tableName: "Decisions", bundle: .cherry).font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("Those that unblock the most work come first", tableName: "Decisions", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
            }
            if let current = model.currentDecision {
                let together = model.decisionGroups, unchecked = withoutChecks(model.decisions)
                let group = together.first { $0.id == model.pickedGroup }, apart = model.pickedGroup == AppModel.noChecks && !unchecked.isEmpty
                HStack(alignment: .top, spacing: 22) {
                    queue(group == nil && !apart ? current : nil, together, unchecked)
                    ZStack(alignment: .top) {
                        if let group {
                            GroupCard(group: group).id(group.id).transition(slide)
                        } else if apart {
                            NoChecksCard(decisions: unchecked).transition(slide)
                        } else {
                            DecisionCard(decision: current)
                                .id(current.card?.id)
                                .transition(slide)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            } else {
                AllDone().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            let waiting = model.answeredStillWaiting
            if !waiting.isEmpty { AnsweredStillWaiting(decisions: waiting) }
        }
        .padding(.leading, 20).padding(.trailing, 30).padding(.vertical, 26)
        .animation(still ? nil : .cherrySpring, value: model.currentDecision?.card?.id)
        .animation(still ? nil : .cherrySpring, value: model.pickedGroup)
    }

    private var slide: AnyTransition {
        if still { return AnyTransition.opacity }
        let forward = model.forward
        let enter = AnyTransition.offset(x: forward ? 56 : -56, y: 0).combined(with: .opacity)
        let leave = AnyTransition.offset(x: forward ? -72 : 72, y: 0).combined(with: .opacity)
        return AnyTransition.asymmetric(insertion: enter, removal: leave)
    }

    private func shared(_ title: String, _ detail: String, _ id: String) -> some View {
        let on = model.pickedGroup == id
        return Button { model.forward = false; model.pickedGroup = id } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold)
                Text(detail).font(.system(size: 12)).foregroundStyle(Color.soft)
            }
            .padding(.horizontal, 13).padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SoftButton(radius: 14, base: on ? 0.15 : 0.06))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func queue(_ current: Decision?, _ together: [DecisionGroup], _ unchecked: [Decision]) -> some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(together) { g in shared(String(localized: "\(g.label): \(g.decisions.count) tasks", table: "Decisions", bundle: .cherry), String(localized: "Answer them together", table: "Decisions", bundle: .cherry), g.id) }
                if !unchecked.isEmpty { shared(String(localized: "\(unchecked.count) tasks wait for checks that do not exist", table: "Decisions", bundle: .cherry), String(localized: "Answering does not help", table: "Decisions", bundle: .cherry), AppModel.noChecks) }
                ForEach(Array(model.decisions.enumerated()), id: \.element.card?.id) { i, d in
                    let on = current != nil && d.card?.id == current?.card?.id
                    Button {
                        model.forward = i > (model.decisions.firstIndex { $0.card?.id == current?.card?.id } ?? 0)
                        model.pickedGroup = nil
                        model.pickedDecision = d.card?.id
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(d.card?.project ?? "").fontWeight(.semibold)
                                Spacer()
                                if d.askedAt != nil { Text("waiting \(age(d.askedAt, model.now))", tableName: "Decisions", bundle: .cherry).foregroundStyle(Color.soft) } // CF-308: no time, no age
                            }
                            .font(.system(size: 12))
                            // CF-607: a single PR approval names the PR, the merge and the deploy; none of it is cut.
                            if d.singlePR != nil {
                                Text(d.question).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text(d.question).lineLimit(2)
                            }
                            Text(d.card?.title ?? "").font(.system(size: 12)).foregroundStyle(Color.soft).lineLimit(1)
                        }
                        .padding(.horizontal, 13).padding(.vertical, 11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(SoftButton(radius: 14, base: on ? 0.15 : 0))
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
        .frame(width: 290)
    }
}

private struct DecisionCard: View {
    let decision: Decision
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var picked: String?
    @State private var sentText: String?

    private var id: String { decision.card?.id ?? "" }
    private var onItsWay: Bool { model.answered(id) }
    /// The choice of findings, when there is one to make.
    private var review: FailedReview? { window == nil ? nil : model.reviews[id].flatMap { $0.problem == nil ? $0 : nil } }
    private var window: AnswerWindow? { if case .yes(let w) = decision.answer { w } else { nil } }
    private var draft: Binding<String> { Binding(get: { model.drafts[id] ?? "" }, set: { model.drafts[id] = $0 }) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if model.heldSendBack(id) != nil { heldSendBack }
                if let approval = decision.singlePR {
                    SinglePRHandoff(approval: approval)
                } else if let stage = model.book.waitingStage(card: id) {
                    StageHandoff(deliverable: stage)
                    if model.canSendBack(decision) { sendBackField }
                } else {
                if model.canAsk(decision) { HelperPanel(decision: decision) }
                if case .no(let why) = decision.answer, !why.isEmpty, !decision.conflictHelp, decision.kind != .merge || decision.card?.phase != .approval { Text(why).font(.system(size: 14, weight: .medium)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
                if let review {
                    ReviewChooser(decision: decision, review: review) { text in picked = own + "review"; model.answer(text, typed: false, to: decision) }
                        .modifier(Choice(decided: onItsWay, chosen: picked == own + "review", still: still))
                } else if window != nil, let problem = model.reviews[id]?.problem { notes([problem]) }
                if let r = recommended {
                    VStack(alignment: .leading, spacing: 8) {
                        Button { pick(r) } label: { OptionLabel(option: r, heading: String(localized: "Recommended", table: "Decisions", bundle: .cherry), big: true, leadsTo: leads(r)) }
                            .buttonStyle(CherryButton())
                            .modifier(Choice(decided: onItsWay && sends(r), chosen: picked == r.label, still: still))
                        if let window, case .copyAndOpen(let text) = r.action { notes(answerNotes(text, window, kind: decision.kind)) }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(recommended != nil || review != nil ? String(localized: "Or choose another way", table: "Decisions", bundle: .cherry) : window == nil ? String(localized: "What you can do", table: "Decisions", bundle: .cherry) : String(localized: "No recommendation was given", table: "Decisions", bundle: .cherry)).font(.system(size: 14, weight: .semibold))
                    ForEach(Array(decision.alternatives.filter(decision.offers).enumerated()), id: \.offset) { _, o in
                        Button { pick(o) } label: { OptionLabel(option: o, heading: nil, big: false, leadsTo: leads(o)) }
                            .buttonStyle(SoftButton(radius: 16, base: 0.1))
                            .modifier(Choice(decided: onItsWay && sends(o), chosen: picked == o.label, still: still))
                    }
                }
                if let window, decision.kind != .merge { ownAnswer(window).modifier(Choice(decided: onItsWay, chosen: picked == own, still: still)) }
                if model.canSendBack(decision) { sendBackField }
                }
                if model.canMarkDelivered(decision) { DeliveredField(decision: decision) }
            }
            .padding(.horizontal, 34).padding(.vertical, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 24))
        .pane(24)
        .task(id: model.briefKey(decision)) {
            // Only for a card he stays on: arrowing past one cancels this.
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { model.briefAround(decision) }
        }
    }

    /// CF-607: a single PR approval is not briefed; its question already says what to do.
    private var talk: HelperTalk? { decision.singlePR == nil ? model.talks[model.choiceKey(decision)] : nil }
    /// Who wrote the question, from how the ask starts.
    private var askedBy: Asker { whoAsked(decision.ask?.text ?? "") }
    private var asker: Speaker { speaker(askedBy) }
    /// The agent's own words: the question, then the reason, as it wrote them.
    private var original: String { decision.reason.isEmpty ? decision.question : decision.question + "\n\n" + decision.reason }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let c = decision.card {
                Button(c.title) { model.openTask = c.id }.buttonStyle(PlainButton()).underline().foregroundStyle(Color.soft).lineLimit(1)
                    .accessibilityHint(Text("Opens the task", tableName: "Decisions", bundle: .cherry))
            }
            BriefCard(brief: talk?.brief.map { displayed($0, for: decision) }, facts: model.facts(for: decision), original: original, speaker: asker, working: talk?.briefing ?? false, fallback: talk?.briefText.map(shownText),
                      failed: talk?.brief == nil && talk?.briefing == false ? talk?.problem.map { String(localized: "No explanation: \($0)", table: "Decisions", bundle: .cherry) } : nil)
        }
    }

    private func leads(_ option: DecisionOption) -> String? { leadsTo(option.key, in: talk?.brief) }

    private let own = "\u{0}own"
    private var recommended: DecisionOption? { decision.recommended.flatMap { decision.offers($0) ? $0 : nil } }
    /// An answer on its way locks only the choices that send one; opening a page or the credentials sheet stays open (CF-308).
    private func sends(_ option: DecisionOption) -> Bool { if case .copyAndOpen = option.action { true } else { false } }
    private func pick(_ option: DecisionOption) {
        // CF-308: a card waiting for a credential name opens its project's credentials sheet; the decision goes once the name is saved.
        if case .openCredentials(let project) = option.action { model.openCredentials(project: project); return }
        // CF-643: Split only fills the Chat; it answers nothing, so the decision stays open and unlocked.
        if case .openChat(let project, let draft) = option.action { model.openChat(project: project, draft: draft, for: decision); return }
        picked = option.label; model.choose(option, for: decision)
    }

    @ViewBuilder private func ownAnswer(_ window: AnswerWindow) -> some View {
        if onItsWay, picked == own, let sentText {
            MessageRow(speaker: .you, detail: String(localized: "to \(answerTarget(askedBy))", table: "Decisions", bundle: .cherry), spoken: sentText) {
                Text(sentText).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            answerField(window)
        }
    }

    private func answerField(_ window: AnswerWindow) -> some View {
        let text = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let problem = text.isEmpty ? nil : answerProblem(text, window)
        func send() {
            guard !text.isEmpty, problem == nil else { return }
            picked = own
            sentText = text
            model.answer(text, typed: true, to: decision)
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Your answer", tableName: "Decisions", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            HStack(spacing: 8) {
                TextField(String(localized: "Your answer to \(answerTarget(askedBy))", table: "Decisions", bundle: .cherry), text: draft)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 18).frame(height: 42)
                    .background(Color.black.opacity(0.42), in: .capsule)
                    .overlay { Capsule().strokeBorder(Color.white.opacity(0.34)) }
                    .onSubmit(send)
                Button(String(localized: "Send", table: "Decisions", bundle: .cherry), action: send).buttonStyle(.glass).controlSize(.large).disabled(text.isEmpty || problem != nil)
            }
            if !text.isEmpty {
                if let problem { notes([problem]) } else { notes([answerReach(window)].compactMap { $0 } + answerNotes(text, window, kind: decision.kind)) }
            }
        }
    }

    /// CF-287: a send-back made after the head moved waits for this card's next approval, also through a question. If
    /// sending it at that approval fails, the approval shows with this row, so it can be cancelled.
    private var heldSendBack: some View {
        let failure = model.heldSendBack(id)?.failure
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                if let failure { Text("This approval was meant to go back to the builder, but sending it failed: \(failure) It is tried again.", tableName: "Decisions", bundle: .cherry) }
                else { Text("A send-back to the builder waits for this card's next approval.", tableName: "Decisions", bundle: .cherry) }
            }
            .font(.system(size: 14, weight: .medium)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            Button(String(localized: "Cancel it", table: "Decisions", bundle: .cherry)) { model.cancelHeld(id) }.buttonStyle(.glass)
        }
    }

    /// CF-287: "approve to ship" can go back to the builder, with a note it gets as material.
    private var sendBackField: some View {
        let note = Binding(get: { model.sendBack15.notes[id] ?? "" }, set: { model.sendBack15.notes[id] = $0 })
        let sending = model.sendBack15.sending.contains(id)
        let tooLong = sendBackNoteProblem(note.wrappedValue)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Send back to the builder", tableName: "Decisions", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            Text("For a conflict or anything else to fix. The builder continues in its thread and the reviewer checks the new commit. Review rounds are not used up.", tableName: "Decisions", bundle: .cherry)
                .font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                TextField(String(localized: "Note for the builder (optional)", table: "Decisions", bundle: .cherry), text: note, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...4)
                    .padding(.horizontal, 18).padding(.vertical, 11)
                    .background(Color.black.opacity(0.42), in: .rect(cornerRadius: 21))
                    .overlay { RoundedRectangle(cornerRadius: 21).strokeBorder(Color.white.opacity(0.34)) }
                Button(String(localized: "Send back", table: "Decisions", bundle: .cherry)) { model.sendBack(decision) }
                    .buttonStyle(.glass).controlSize(.large).disabled(sending || tooLong != nil)
            }
            if let tooLong { notes([tooLong]) }
        }
    }

    private func notes(_ lines: [String]) -> some View {
        ForEach(lines, id: \.self) { Text($0).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
    }
}

/// CF-312: closes a card whose work is already done. The card goes to Done and the dispatcher stops following it.
private struct DeliveredField: View {
    let decision: Decision
    @Environment(AppModel.self) private var model
    private var id: String { decision.card?.id ?? "" }

    var body: some View {
        let key = model.deliveredKey(id, on: model.store)
        let reason = Binding(get: { model.delivered16.reasons[key] ?? "" }, set: { model.delivered16.reasons[key] = $0 })
        let marking = model.delivered16.marking.contains(key)
        let tooLong = deliveredReasonProblem(reason.wrappedValue)
        let wait = model.deliveryWait(decision)
        VStack(alignment: .leading, spacing: 8) {
            Text("Mark as delivered", tableName: "Decisions", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            Text("When the work is already done. The card moves to Done, gets a comment from you, and no agent picks it up again.", tableName: "Decisions", bundle: .cherry)
                .font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                TextField(String(localized: "Reason (optional)", table: "Decisions", bundle: .cherry), text: reason, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...3)
                    .padding(.horizontal, 18).padding(.vertical, 11)
                    .background(Color.black.opacity(0.42), in: .rect(cornerRadius: 21))
                    .overlay { RoundedRectangle(cornerRadius: 21).strokeBorder(Color.white.opacity(0.34)) }
                Button(String(localized: "Mark as delivered", table: "Decisions", bundle: .cherry)) { model.markDelivered(decision) }
                    .buttonStyle(.glass).controlSize(.large).disabled(marking || tooLong != nil || wait != nil)
            }
            ForEach([tooLong, wait].compactMap { $0 }, id: \.self) { Text($0).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// CF-312: cards answered from here that still wait in Needs you. They left the decisions, but can still be closed.
private struct AnsweredStillWaiting: View {
    let decisions: [Decision]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Answered, still in Needs you", tableName: "Decisions", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            ForEach(decisions, id: \.card?.id) { d in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: d.card?.title ?? "").fontWeight(.medium).lineLimit(1)
                    DeliveredField(decision: d)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.45), in: .rect(cornerRadius: 22))
        .pane(22)
    }
}

/// The speaker for whoever wrote the question.
private func speaker(_ asker: Asker) -> Speaker {
    switch asker {
    case .builder: return .builder
    case .verifier: return .verifier
    case .decider: return .decider
    case .dispatcher: return .dispatcher
    }
}

/// Questions to a separate agent, to understand the decision first. Nothing here answers the dispatcher.
private struct HelperPanel: View {
    let decision: Decision
    @Environment(AppModel.self) private var model
    @State private var open = false
    @State private var dismissed = false

    /// Shown in the app's language; the helper always gets the same English question.
    private let ready: [(shown: String, sent: String)] = [
        (String(localized: "Explain this in plain words", table: "Decisions", bundle: .cherry), "Explain this in plain words"),
        (String(localized: "What happens with each choice?", table: "Decisions", bundle: .cherry), "What happens with each choice?"),
        (String(localized: "What would you do, and why?", table: "Decisions", bundle: .cherry), "What would you do, and why?"),
    ]
    /// A turn as the screen shows it: the first one under the caption of the ready question that sent it, anything typed as written.
    private func shown(_ t: HelperTalk.Turn, at i: Int) -> String {
        guard let p = PresetTurn.shown(model.presetAsked[key], at: i), ready.indices.contains(p) else { return t.question }
        return ready[p].shown
    }
    private var key: String { model.choiceKey(decision) }
    private var talk: HelperTalk { model.talks[key] ?? HelperTalk() }
    private var draft: Binding<String> { Binding(get: { model.talkDrafts[key] ?? "" }, set: { model.talkDrafts[key] = $0 }) }

    var body: some View {
        Group {
            if open {
                chat
                    .dismissOnOutsideClick(
                        id: "helper-panel-\(key)",
                        isPresented: { open && !model.featureOpen && !model.addingProject },
                        kind: .overlay,
                        zOrder: PanelLayer.inlinePanel
                    ) {
                        dismissed = true
                        open = false
                    }
            } else {
                Button(String(localized: "Ask about this", table: "Decisions", bundle: .cherry)) {
                    dismissed = false
                    open = true
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            }
        }
        .task {
            await model.openTalk(decision)
            if !dismissed && (!talk.turns.isEmpty || talk.problem != nil) {
                open = true
            }
        }
    }

    private var chat: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Ask about this", tableName: "Decisions", bundle: .cherry).font(.system(size: 14, weight: .semibold))
                Text("A separate helper reads the card and the code, and answers only you. Nothing you write here goes on the card or to the builder.", tableName: "Decisions", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(talk.turns.enumerated()), id: \.offset) { i, t in turn(t, at: i) }
            if talk.working {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("The helper is looking into it. This can take a minute or two.", tableName: "Decisions", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
                }
            }
            if talk.briefing && !talk.working { Text("The helper is writing the brief. You can ask once it is done.", tableName: "Decisions", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true) }
            if let problem = talk.problem {
                HStack {
                    Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                    if !busy, let last = talk.turns.last, last.answer == nil {
                        Button(String(localized: "Try again", table: "Decisions", bundle: .cherry)) { model.retryHelper(about: decision) }.buttonStyle(.glass)
                    }
                }
            }
            if talk.turns.isEmpty { HStack(spacing: 8) { ForEach(Array(ready.enumerated()), id: \.offset) { p, q in Button(q.shown) { model.askHelper(q.sent, preset: p, about: decision) }.buttonStyle(.glass).disabled(busy) } } }
            field
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 18))
    }

    private func turn(_ t: HelperTalk.Turn, at i: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            MessageRow(speaker: .you, detail: String(localized: "to the helper", table: "Decisions", bundle: .cherry), spoken: shown(t, at: i)) {
                Text(shown(t, at: i)).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
            }
            if t.blocks != nil || t.answer != nil { HelperAnswer(turn: t) }
        }
    }

    /// Writing the brief or an answer. Nothing else is asked meanwhile.
    private var busy: Bool { talk.working || talk.briefing }

    private var field: some View {
        let text = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        func ask() { if !text.isEmpty, !busy { model.askHelper(text, about: decision) } }
        return HStack(spacing: 8) {
            TextField(talk.turns.isEmpty ? String(localized: "Or ask the helper your own question", table: "Decisions", bundle: .cherry) : String(localized: "Ask the helper something else", table: "Decisions", bundle: .cherry), text: draft)
                .textFieldStyle(.plain)
                .padding(.horizontal, 18).frame(height: 38)
                .background(Color.black.opacity(0.42), in: .capsule)
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.34)) }
                .onSubmit(ask)
            Button(String(localized: "Ask", table: "Decisions", bundle: .cherry), action: ask).buttonStyle(.glass).controlSize(.large).disabled(text.isEmpty || busy)
        }
    }
}

/// One answer of the helper: its blocks when they came in the catalog's shape, else its text.
private struct HelperAnswer: View {
    let turn: HelperTalk.Turn

    private var spoken: String {
        if let blocks = turn.blocks { return blocks.flatMap(\.texts).joined(separator: ". ") }
        return turn.answer.map(shownText) ?? ""
    }

    var body: some View {
        MessageRow(speaker: .helper, detail: String(localized: "only you see this", table: "Decisions", bundle: .cherry), spoken: spoken) {
            if let blocks = turn.blocks {
                ExplainBlocksView(blocks: blocks)
            } else {
                Text(styled(turn.answer.map(shownText) ?? "")).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Bold and code, with the line breaks kept.
    private func styled(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

/// Several cards that need the same harmless answer. Every one is shown before anything is sent.
private struct GroupCard: View {
    let group: DecisionGroup
    @Environment(AppModel.self) private var model
    @State private var out: Set<String> = []

    private var chosen: Set<String> { Set(group.decisions.compactMap { $0.card?.id }).subtracting(out) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("\(group.label): \(group.decisions.count) tasks", tableName: "Decisions", bundle: .cherry).font(.system(size: 28, weight: .semibold)).tracking(-0.4)
                Text("The dispatcher asks all of these for the same thing. Each gets the reply \u{201C}\(group.reply)\u{201D}", tableName: "Decisions", bundle: .cherry).font(.system(size: 15)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                ForEach(group.decisions, id: \.card?.id) { row($0) }
                Button { model.answerTogether(group, only: chosen) } label: {
                    Text("\(group.label) on \(chosen.count) tasks", tableName: "Decisions", bundle: .cherry)
                        .font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 22).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(CherryButton())
                .disabled(chosen.isEmpty)
                .opacity(chosen.isEmpty ? 0.4 : 1)
            }
            .padding(.horizontal, 34).padding(.vertical, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 24))
        .pane(24)
    }

    private func row(_ d: Decision) -> some View {
        let id = d.card?.id ?? ""
        return Toggle(isOn: Binding(get: { !out.contains(id) }, set: { on in if on { out.remove(id) } else { out.insert(id) } })) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(d.card?.project ?? "").fontWeight(.semibold)
                    Text(d.card?.title ?? "").lineLimit(1)
                    Spacer()
                    if d.askedAt != nil { Text("waiting \(age(d.askedAt, model.now))", tableName: "Decisions", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft) }
                }
                Text(d.reason).font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            .padding(.leading, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.checkbox)
        .padding(14)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 14))
    }
}

/// Answering these only makes them ask again, so this explains the two ways out instead.
private struct NoChecksCard: View {
    let decisions: [Decision]
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("These wait for checks that do not exist", tableName: "Decisions", bundle: .cherry).font(.system(size: 28, weight: .semibold)).tracking(-0.4).fixedSize(horizontal: false, vertical: true)
                Text("The dispatcher waits for a required check on the pull request, and found none. \u{201C}Check again\u{201D} makes it wait another hour and ask again.", tableName: "Decisions", bundle: .cherry).font(.system(size: 15)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                Text("Two ways out", tableName: "Decisions", bundle: .cherry).font(.system(size: 14, weight: .semibold))
                Text("1. Make a check required on GitHub, for the branch the pull request goes to.\n2. Let the review start without one: set \u{201C}requireCi\u{201D}: false for the repo in the dispatcher\u{2019}s config.json. It applies to every task in that repo.", tableName: "Decisions", bundle: .cherry).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text("After that, choose Check again on each task.", tableName: "Decisions", bundle: .cherry).font(.system(size: 14))
                ForEach(decisions, id: \.card?.id) { d in
                    Button { model.forward = true; model.pickedGroup = nil; model.pickedDecision = d.card?.id } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(d.card?.title ?? "").fontWeight(.semibold).lineLimit(1)
                            Text(d.card?.repo ?? "").font(.system(size: 13)).foregroundStyle(Color.soft)
                        }
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(SoftButton(radius: 14, base: 0.06))
                }
            }
            .padding(.horizontal, 34).padding(.vertical, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 24))
        .pane(24)
    }
}

/// Which findings of a failed review to fix, and what happens to the others.
private struct ReviewChooser: View {
    let decision: Decision, review: FailedReview
    let send: (String) -> Void
    @Environment(AppModel.self) private var model
    @State private var showText = false

    private var key: String { model.choiceKey(decision) }
    private var left: Set<Int> { model.leftOut[key] ?? [] }
    private var fixing: Set<Int> { Set(review.findings.map(\.number)).subtracting(left) }
    private var rest: Binding<FailedReview.Rest> { Binding(get: { model.rest[key] ?? .leaveOut }, set: { model.rest[key] = $0 }) }

    private func ticked(_ n: Int) -> Binding<Bool> {
        Binding(get: { !left.contains(n) }, set: { on in
            var now = left
            if on { now.remove(n) } else { now.insert(n) }
            model.leftOut[key] = now
        })
    }

    var body: some View {
        let reply = review.reply(fixing: fixing, rest: rest.wrappedValue)
        VStack(alignment: .leading, spacing: 16) {
            (review.ledger
                 ? Text("It failed \(review.failures) reviews so far. What you untick is dropped: it becomes a follow-up task and no review may fail because of it. Untick all to accept the commit that was reviewed.", tableName: "Decisions", bundle: .cherry)
                 : Text("It failed \(review.failures) reviews so far. The builder gets one round. If that fails too, it comes straight back to you.", tableName: "Decisions", bundle: .cherry))
                .font(.system(size: 15)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            Text("Tick what the builder should fix", tableName: "Decisions", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            ForEach(review.findings) { row($0) }
            if !left.isEmpty, reply != nil { others }
            if let reply {
                DisclosureGroup(String(localized: "What the builder gets", table: "Decisions", bundle: .cherry), isExpanded: $showText) {
                    Text(reply).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                }
                ForEach(review.notes(fixing: fixing, rest: rest.wrappedValue), id: \.self) { Text($0).font(.system(size: 13)).foregroundStyle(Color.amber) }
                if let tooLong = review.replyProblem(fixing: fixing, rest: rest.wrappedValue) {
                    Text(tooLong).font(.system(size: 13)).foregroundStyle(Color.amber)
                } else {
                Button { send(reply) } label: {
                    Text(review.ledger && fixing.isEmpty ? String(localized: "Move all to follow-ups", table: "Decisions", bundle: .cherry) : left.isEmpty ? String(localized: "Fix all of them", table: "Decisions", bundle: .cherry) : String(localized: "Fix the \(fixing.count) ticked ones", table: "Decisions", bundle: .cherry))
                        .font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 22).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(CherryButton())
                }
            } else {
                Text("Tick at least one, or write your own answer below.", tableName: "Decisions", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.amber)
            }
        }
    }

    private func row(_ f: Finding) -> some View {
        Toggle(isOn: ticked(f.number)) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "\(review.ledger ? "F" : "")\(f.number). \(f.shown)").font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
                if let again = review.again[f.number] { Text(again).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.amber) }
            }
            .padding(.leading, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.checkbox)
        .padding(14)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 14))
    }

    private var others: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(String(localized: "The others", table: "Decisions", bundle: .cherry), selection: rest) {
                Text("Leave them out", tableName: "Decisions", bundle: .cherry).tag(FailedReview.Rest.leaveOut)
                Text("Describe as a new task", tableName: "Decisions", bundle: .cherry).tag(FailedReview.Rest.newTask)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 480)
            Text(review.ledger
                 ? (rest.wrappedValue == .newTask ? String(localized: "The dispatcher lists them on the card as follow-ups when the task finishes.", table: "Decisions", bundle: .cherry) : String(localized: "They are dropped from this task.", table: "Decisions", bundle: .cherry))
                 : rest.wrappedValue == .newTask ? String(localized: "The builder describes them in a comment on the card. The new task is yours to create.", table: "Decisions", bundle: .cherry) : String(localized: "The next review is told not to fail because of them.", table: "Decisions", bundle: .cherry))
                .font(.system(size: 13)).foregroundStyle(Color.soft)
        }
    }
}

/// Once something was chosen, it lights up and the rest dim.
private struct Choice: ViewModifier {
    let decided: Bool, chosen: Bool, still: Bool
    func body(content: Content) -> some View {
        content
            .brightness(decided && chosen ? 0.12 : 0)
            .opacity(decided && !chosen ? 0.35 : 1)
            .disabled(decided)
            .animation(still ? nil : .easeOut(duration: 0.2), value: decided)
    }
}

/// Answers that can still be undone, and what went wrong with earlier ones. In the window and in the menu bar panel.
struct AnswersOnTheirWay: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        if !model.troubles.isEmpty || !model.outbox.items.isEmpty {
            VStack(spacing: 10) {
                ForEach(model.troubles) { trouble($0) }
                ForEach(model.outbox.items.filter { $0.group == nil }) { item($0) }
                ForEach(groupIDs, id: \.self) { together($0) }
            }
            .transition(still ? AnyTransition.opacity : AnyTransition.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var groupIDs: [String] { Set(model.outbox.items.compactMap(\.group)).sorted() }

    private func together(_ id: String) -> some View {
        let all = model.outbox.items.filter { $0.group == id }, started = model.outboxStarted(id), open = all.filter { !$0.sending }.count
        return HStack(spacing: 12) {
            if started { ProgressView().controlSize(.small).frame(width: 22, height: 22) } else { Countdown(until: all.first?.sendAt ?? .now, still: still).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 1) {
                (started ? Text("Sending, \(all.count) left", tableName: "Decisions", bundle: .cherry) : Text("Answer to \(all.count) tasks: \(all.first?.text ?? "")", tableName: "Decisions", bundle: .cherry)).fontWeight(.medium).lineLimit(1)
                Text(all.map(\.title).joined(separator: ", ")).font(.system(size: 12)).foregroundStyle(Color.soft).lineLimit(1)
            }
            Spacer(minLength: 8)
            if open > 0 {
                Button(started ? String(localized: "Stop", table: "Decisions", bundle: .cherry) : String(localized: "Undo", table: "Decisions", bundle: .cherry)) { model.undoTogether(id) }.buttonStyle(.glass).controlSize(.large)
                    .accessibilityLabel(started ? Text("Stop the answers that were not sent yet", tableName: "Decisions", bundle: .cherry) : Text("Undo all \(all.count) answers", tableName: "Decisions", bundle: .cherry))
            }
        }
        .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 9)
        .background(Color.black.opacity(0.55), in: .rect(cornerRadius: 22))
        .pane(22)
    }

    private func item(_ a: PendingAnswer) -> some View {
        HStack(spacing: 12) {
            if a.sending { ProgressView().controlSize(.small).frame(width: 22, height: 22) } else { Countdown(until: a.sendAt, still: still).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 1) {
                (a.sending ? Text("Sending your answer", tableName: "Decisions", bundle: .cherry) : Text("Answer: \(a.text)", tableName: "Decisions", bundle: .cherry)).fontWeight(.medium).lineLimit(1)
                Text(a.title).font(.system(size: 12)).foregroundStyle(Color.soft).lineLimit(1)
            }
            Spacer(minLength: 8)
            if !a.sending { Button(String(localized: "Undo", table: "Decisions", bundle: .cherry)) { model.undo(a.id) }.buttonStyle(.glass).controlSize(.large).accessibilityLabel(Text("Undo the answer to \(a.title)", tableName: "Decisions", bundle: .cherry)) }
        }
        .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 9)
        .background(Color.black.opacity(0.55), in: .rect(cornerRadius: 22))
        .pane(22)
    }

    private func trouble(_ t: AnswerTrouble) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t.title).fontWeight(.semibold).lineLimit(1)
            Text(t.message).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if let card = model.task(t.card) { Button(String(localized: "Open the card", table: "Decisions", bundle: .cherry)) { model.open(card.url) }.buttonStyle(.glass) }
                Button(String(localized: "Dismiss", table: "Decisions", bundle: .cherry)) { model.dismiss(t) }.buttonStyle(.glass)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.black.opacity(0.55), in: .rect(cornerRadius: 22))
        .pane(22)
    }
}

/// A ring that drains, or the seconds left when motion is reduced.
private struct Countdown: View {
    let until: Date, still: Bool

    var body: some View {
        if still {
            TimelineView(.periodic(from: .now, by: 0.5)) { t in Text("\(Int(left(t.date).rounded(.up)))").monospacedDigit().frame(width: 22, height: 22) }
        } else {
            TimelineView(.animation) { t in
                ZStack {
                    Circle().stroke(Color.white.opacity(0.2), lineWidth: 3)
                    Circle().trim(from: 0, to: left(t.date) / Outbox.delay).stroke(Color.live, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
                }
                .frame(width: 20, height: 20)
            }
        }
    }

    private func left(_ now: Date) -> Double { min(Outbox.delay, max(0, until.timeIntervalSince(now))) }
}

private struct OptionLabel: View {
    let option: DecisionOption, heading: String?, big: Bool
    /// What the brief says this choice leads to, as a second line under the detail.
    var leadsTo: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let heading { Text(heading).font(.system(size: 13, weight: .medium)) }
            Text(option.label).font(.system(size: big ? 20 : 15, weight: .semibold)).multilineTextAlignment(.leading)
            if !option.detail.isEmpty { Text(option.detail).font(.system(size: big ? 14 : 13)).multilineTextAlignment(.leading) } // an Operator option has none (CF-643)
            if let leadsTo { Text("Then: \(leadsTo)", tableName: "Decisions", bundle: .cherry).font(.system(size: big ? 14 : 13)).opacity(0.85).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true) }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, big ? 22 : 18).padding(.vertical, big ? 16 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The two circles meet and become one.
struct AllDone: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var met = false
    @State private var checked = false

    var body: some View {
        VStack(spacing: 16) {
            GlassEffectContainer(spacing: 30) {
                ZStack {
                    Color.clear.frame(width: 148, height: 148).glassEffect(.regular.tint(Color.cherry.opacity(0.28)), in: .circle).offset(x: met ? 0 : -96)
                    Color.clear.frame(width: 148, height: 148).glassEffect(.regular.tint(Color.cherry.opacity(0.28)), in: .circle).offset(x: met ? 0 : 96)
                }
                .frame(width: 340, height: 160)
            }
            .overlay {
                Path { p in p.move(to: CGPoint(x: 4, y: 20)); p.addLine(to: CGPoint(x: 18, y: 34)); p.addLine(to: CGPoint(x: 45, y: 4)) }
                    .trim(from: 0, to: checked ? 1 : 0)
                    .stroke(.white, style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
                    .frame(width: 49, height: 38)
            }
            .accessibilityHidden(true)
            Text("Nothing needs you", tableName: "Decisions", bundle: .cherry).font(.system(size: 38, weight: .semibold)).tracking(-1)
            Text("The agents have what they need.", tableName: "Decisions", bundle: .cherry).font(.system(size: 16)).foregroundStyle(Color.soft)
            Button(String(localized: "Open the board", table: "Decisions", bundle: .cherry)) { model.screen = .board }.buttonStyle(.glass).controlSize(.large)
        }
        .onAppear {
            withAnimation(still ? nil : .spring(response: 0.8, dampingFraction: 0.75)) { met = true }
            withAnimation(still ? nil : .easeOut(duration: 0.45).delay(0.7)) { checked = true }
        }
    }
}

/// CF-607: on a decision or a card panel, an `approve single PR` ask leads to the deliverable's Approve single PR panel,
/// with the PR links and the state of the checks beside the button. The approval is made there, never here.
struct SinglePRHandoff: View {
    let approval: SinglePRApprovalAsk
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("You approve it on the deliverable, in Approve single PR, which records the commits you approved.", tableName: "Decisions", bundle: .cherry)
                .font(.system(size: 14)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .center, spacing: 16) {
                Button { model.openSinglePRApproval(approval.deliverable) } label: {
                    Text("Review and approve", tableName: "Decisions", bundle: .cherry).font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 5)
                }
                .buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(Color.cherry).controlSize(.large)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(approval.prs.enumerated()), id: \.offset) { _, pr in
                        if let url = pr.url {
                            Link(destination: url) { Text(verbatim: pr.label) }.font(.system(size: 13, design: .monospaced))
                        } else {
                            Text(verbatim: pr.label).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                    ForEach(Array(approval.checks.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: "\(line.label): \(line.value)").font(.system(size: 13))
                            .foregroundStyle(line.isProblem ? Color.amber : Color.soft)
                    }
                }
            }
            ForEach(Array(approval.blockers.enumerated()), id: \.offset) { _, why in
                Text(verbatim: why).font(.system(size: 14, weight: .medium)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
