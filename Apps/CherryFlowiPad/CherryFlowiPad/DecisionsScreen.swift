import CherryCore
import SwiftUI

/// The decisions waiting for the user, as the Mac lists them. A reply option is a button; without one there is a text field.
/// Send starts the Mac's 5 seconds with an Undo; then the answer is posted as the user's comment, and the decision leaves the
/// list on the refresh after Mac said 200.
struct DecisionsScreen: View {
    let model: RemoteBoardModel
    @State private var openCard: RemoteCard?

    var body: some View {
        NavigationStack {
            Group {
                if model.decisions.isEmpty && model.returned.isEmpty {
                    ContentUnavailableView {
                        Label(model.snapshot == nil && model.refreshing ? "Reading decisions…" : "Nothing waits for you",
                              systemImage: "checkmark.bubble")
                    } description: {
                        Text(emptyText)
                    } actions: {
                        Button("Refresh") { Task { await model.refresh() } }.disabled(model.refreshing)
                    }
                } else {
                    List {
                        if !model.returned.isEmpty {
                            Section("Answers to check") {
                                ForEach(model.returned) { r in ReturnedRow(returned: r) { model.dismiss(r) } }
                            }
                        }
                        Section {
                            ForEach(model.decisions) { decision in
                                DecisionRow(decision: decision, model: model, open: { openCard = $0 })
                            }
                        }
                    }
                    .refreshable { await model.refresh() }
                }
            }
            .navigationTitle("Decisions")
            .sheet(item: $openCard) { card in CardSheet(card: card, model: model) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await model.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .disabled(model.refreshing)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let problem = model.snapshotProblem ?? (model.snapshot?.dispatcherReadable == false ? unreadable : nil) {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 6).background(.bar)
                }
            }
        }
    }

    private let unreadable = "Your Mac could not read the dispatcher's state, so no decisions can be shown."

    private var emptyText: String {
        if let problem = model.snapshotProblem { return problem }
        if model.snapshot?.dispatcherReadable == false { return unreadable }
        return "Questions from your agents show up here when you open the app."
    }
}

private struct DecisionRow: View {
    let decision: RemoteSnapshot.Decision
    @Bindable var model: RemoteBoardModel
    let open: (RemoteCard) -> Void
    @State private var opening = false
    @State private var openProblem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(decision.project).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text("· \(decision.title)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Text(decision.card).font(.caption2.monospaced()).foregroundStyle(.tertiary)
            }
            Text(decision.question).font(.body).textSelection(.enabled)

            if let pending = model.answers.pending(decision.card) {
                PendingView(pending: pending) { model.undo(decision.card) }
            } else if model.answers.answered(decision) {
                // The Mac took an answer to this question; it leaves the list once a refresh shows the dispatcher has it.
                EmptyView()
            } else if decision.answerWindow == nil {
                Text("The dispatcher is not waiting for an answer right now.").font(.callout).foregroundStyle(.secondary)
            } else if !decision.replies.isEmpty {
                // Recommended first, as the snapshot lists them.
                FlowButtons(options: decision.replies) { option in
                    if let text = option.text { model.answer(text, typed: false, to: decision) }
                }
            } else {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Your answer", text: draft, axis: .vertical)
                        .lineLimit(1...6)
                        .textFieldStyle(.roundedBorder)
                    Button("Send") { model.answer(model.answerDrafts[decision.card] ?? "", typed: true, to: decision) }
                        .buttonStyle(.borderedProminent)
                        .disabled((model.answerDrafts[decision.card] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            // Pull requests open in the browser; the card opens in the same sheet as on the Board tab.
            let links = decision.options.filter { ($0.action == .openPR && $0.url != nil) || $0.action == .openCard }
            if !links.isEmpty {
                HStack(spacing: 12) {
                    ForEach(links, id: \.label) { o in
                        if o.action == .openCard {
                            // From the board, or read by id when the board read failed.
                            Button(o.label) {
                                opening = true
                                Task {
                                    if let card = await model.card(for: decision) { open(card) } else { openProblem = "The card could not be read from your Mac." }
                                    opening = false
                                }
                            }
                            .font(.callout).buttonStyle(.borderless).disabled(opening)
                        } else if let url = o.url {
                            Link(o.label, destination: url).font(.callout)
                        }
                    }
                }
            }

            if let openProblem { Text(openProblem).font(.callout).foregroundStyle(.orange) }
            if let note = model.answerNotes[decision.card] {
                Text(note).font(.callout).foregroundStyle(note.hasPrefix("Answer sent") ? Color.secondary : Color.orange)
            }
        }
        .padding(.vertical, 6)
    }

    private var draft: Binding<String> {
        Binding(get: { model.answerDrafts[decision.card] ?? "" }, set: { model.answerDrafts[decision.card] = $0 })
    }
}

/// "Sending in 5 s" with Undo, counting down; "Sending…" once it is handed over and can no longer be taken back.
private struct PendingView: View {
    let pending: PendingAnswer
    let undo: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                if pending.sending {
                    Text("Sending…")
                } else {
                    let left = max(0, Int(pending.sendAt.timeIntervalSince(context.date).rounded(.up)))
                    Text("Sending in \(left) s")
                    Button("Undo", action: undo).buttonStyle(.bordered)
                }
                Spacer(minLength: 0)
            }
            .font(.callout.monospacedDigit())
        }
        Text("“\(pending.text)”").font(.callout).foregroundStyle(.secondary).lineLimit(3)
    }
}

private struct FlowButtons: View {
    let options: [RemoteSnapshot.Option]
    let choose: (RemoteSnapshot.Option) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(options, id: \.label) { o in
                VStack(alignment: .leading, spacing: 2) {
                    if o.recommended {
                        Button(o.label) { choose(o) }.buttonStyle(.borderedProminent)
                    } else {
                        Button(o.label) { choose(o) }.buttonStyle(.bordered)
                    }
                    if !o.detail.isEmpty { Text(o.detail).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
}

/// An answer that came back after its question left the list: what was written, and why it was not sent.
private struct ReturnedRow: View {
    let returned: ReturnedAnswer
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(returned.title).font(.callout.weight(.semibold))
                Spacer()
                Button("Dismiss", action: dismiss).buttonStyle(.borderless).font(.callout)
            }
            Text(returned.why).font(.callout).foregroundStyle(.orange)
            if !returned.text.isEmpty {
                Text("“\(returned.text)”").font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(.vertical, 4)
    }
}
