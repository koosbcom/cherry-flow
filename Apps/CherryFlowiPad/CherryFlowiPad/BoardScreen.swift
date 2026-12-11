import CherryCore
import SwiftUI

/// The Mac's board on the iPad: side-by-side columns in regular width, one column at a time from a picker in compact width.
/// Tapping a card opens its sheet; the Move menu on a card and the sheet's Move buttons are the main way to move it, and in
/// the side-by-side columns a card can also be dragged to a column it may go to.
struct BoardScreen: View {
    @Environment(Connection.self) private var connection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var model: RemoteBoardModel
    @State private var openCard: RemoteCard?
    @State private var pickedColumn: ListKind = .toDo

    init(connection: Connection) {
        _model = State(initialValue: RemoteBoardModel(agent: { [weak connection] in connection?.agent() }))
    }

    var body: some View {
        NavigationStack {
            Group {
                if let board = model.board {
                    if sizeClass == .compact { compact(board) } else { sideBySide(board) }
                } else if model.refreshing {
                    ProgressView("Reading the board…")
                } else {
                    ContentUnavailableView {
                        Label("No board yet", systemImage: "rectangle.split.3x1")
                    } description: {
                        Text(model.problem ?? "Pull down or tap Refresh to read the board from your Mac.")
                    } actions: {
                        Button("Refresh") { Task { await model.refresh() } }
                    }
                }
            }
            .navigationTitle("Cherry Flow")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await model.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .disabled(model.refreshing)
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button("Disconnect", role: .destructive) { connection.disconnect() }
                }
            }
            .safeAreaInset(edge: .bottom) { statusBar }
            .sheet(item: $openCard) { card in CardSheet(card: card, model: model) }
        }
        // On launch and each time the app comes to the front; nothing else reads the board while it is open.
        .task { await model.refresh() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await model.refresh() } } }
    }

    private var statusBar: some View {
        VStack(spacing: 4) {
            if let notice = model.notice {
                Text(notice).font(.callout.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.thinMaterial, in: Capsule())
            }
            HStack(spacing: 6) {
                if model.refreshing { ProgressView().controlSize(.mini) }
                if model.problem != nil { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                Text(model.statusLine)
            }
            .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(.bar)
    }

    // MARK: Layouts

    private func sideBySide(_ board: RemoteBoard) -> some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(board.columns, id: \.kind) { column in
                    ColumnView(column: column, model: model, draggable: true, open: { openCard = $0 })
                        .frame(width: 300)
                }
            }
            .padding()
        }
    }

    private func compact(_ board: RemoteBoard) -> some View {
        VStack(spacing: 0) {
            Picker("Column", selection: $pickedColumn) {
                ForEach(board.columns, id: \.kind) { c in Text("\(c.kind.rawValue) (\(c.cards.count))").tag(c.kind) }
            }
            .pickerStyle(.menu)
            .padding(.horizontal)
            let cards = board.columns.first { $0.kind == pickedColumn }?.cards ?? []
            List {
                ForEach(cards) { card in
                    CardTile(card: card, model: model).contentShape(Rectangle()).onTapGesture { openCard = card }
                }
                if cards.isEmpty { Text("No cards").foregroundStyle(.secondary) }
            }
            .listStyle(.plain)
            .refreshable { await model.refresh() }
        }
    }
}

private struct ColumnView: View {
    let column: RemoteColumn
    let model: RemoteBoardModel
    let draggable: Bool
    let open: (RemoteCard) -> Void
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(column.kind.rawValue).font(.headline)
                Spacer()
                Text("\(column.cards.count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(column.cards) { card in
                        let tile = CardTile(card: card, model: model)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                            .onTapGesture { open(card) }
                        // Drag is an extra: allowed only from a card that has somewhere to go, and the buttons stay the main way.
                        if draggable && !model.moves(for: card).isEmpty && !model.busyCards.contains(card.id) {
                            tile.draggable(RemoteBoard.dragPayload(card: card.id, token: model.dragToken))
                        } else {
                            tile
                        }
                    }
                    if column.cards.isEmpty { Text("No cards").font(.callout).foregroundStyle(.secondary).padding(.top, 8) }
                }
            }
            .refreshable { await model.refresh() }
        }
        .padding(10)
        .background(targeted ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 14))
        .dropDestination(for: String.self) { ids, _ in
            model.dropped(ids, on: column.kind)
        } isTargeted: { over in
            targeted = over && acceptsDrop
        }
    }

    /// Only Ready, Backlog and Discarded take cards by hand, and only lists on the board; the card and the token are checked on the drop.
    private var acceptsDrop: Bool { [.ready, .backlog, .discarded].contains(column.kind) && model.board?.listIDs[column.kind] != nil }
}

/// A card's face, with the Move menu as its context menu.
struct CardTile: View {
    let card: RemoteCard
    let model: RemoteBoardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(card.project).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if let topic = card.topic { Text("· \(topic)").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 0)
                if model.busyCards.contains(card.id) { ProgressView().controlSize(.mini) }
            }
            Text(card.title).font(.body).lineLimit(3)
            Text(card.id).font(.caption2.monospaced()).foregroundStyle(.tertiary)
        }
        .contextMenu {
            let moves = model.moves(for: card)
            ForEach(moves, id: \.self) { kind in
                Button("Move to \(kind.rawValue)") { model.move(card, to: kind) }
            }
            .disabled(model.busyCards.contains(card.id))
        }
    }
}
