import CherryCore
import SwiftUI

/// One card: its text, latest 50 comments, the Mac's Move buttons and a comment field. Comments are read each time it opens.
struct CardSheet: View {
    let card: RemoteCard
    @Bindable var model: RemoteBoardModel
    @Environment(\.dismiss) private var dismiss

    /// The card as the board now has it, Backlog and Discarded included, so a move shows its new column and buttons.
    private var current: RemoteCard { model.current(card) }

    var body: some View {
        let card = current, busy = model.busyCards.contains(card.id)
        NavigationStack {
            Form {
                Section {
                    Text(card.title).font(.title3.weight(.semibold))
                    LabeledContent("Column", value: card.list.rawValue)
                    LabeledContent("Project", value: card.project)
                    if let topic = card.topic { LabeledContent("Topic", value: topic) }
                }

                let moves = model.moves(for: card)
                if !moves.isEmpty || model.notices[card.id] != nil {
                    Section {
                        if !moves.isEmpty {
                            HStack(spacing: 8) {
                                ForEach(moves, id: \.self) { kind in
                                    Button("Move to \(kind.rawValue)") { model.move(card, to: kind) }
                                        .buttonStyle(.bordered)
                                }
                                if busy { ProgressView() }
                            }
                            .disabled(busy)
                        }
                        if let notice = model.notices[card.id] { Text(notice).font(.callout).foregroundStyle(.secondary) }
                    }
                }

                if !card.desc.isEmpty {
                    Section("The card") {
                        Text(card.desc).font(.callout).textSelection(.enabled)
                    }
                }

                Section {
                    TextField("Add a comment", text: draft, axis: .vertical).lineLimit(2...8)
                        .disabled(busy) // what was sent is what gets cleared
                    Button {
                        model.sendComment(on: card.id)
                    } label: {
                        if busy { ProgressView() } else { Text("Send") }
                    }
                    .disabled(busy || RemoteBoard.commentProblem(draft.wrappedValue) != nil)
                } footer: {
                    let units = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count
                    if units > 16_384 { Text("A comment takes at most 16,384 characters") }
                }

                Section("Comments") {
                    if let problem = model.commentsProblem[card.id] { Text(problem).foregroundStyle(.red) }
                    let list = Array((model.comments[card.id] ?? []).prefix(50))
                    if list.isEmpty && model.commentsProblem[card.id] == nil { Text("No comments yet").foregroundStyle(.secondary) }
                    ForEach(Array(list.enumerated()), id: \.offset) { _, c in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(c.at.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            Text(c.text).font(.callout).textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle(card.id)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: card.id) { await model.loadComments(card.id) }
        }
    }

    private var draft: Binding<String> {
        Binding(get: { model.commentDrafts[card.id] ?? "" }, set: { model.commentDrafts[card.id] = $0 })
    }
}
