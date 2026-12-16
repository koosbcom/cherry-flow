import CherryCore
import SwiftUI

struct BoardView: View {
    @Environment(AppModel.self) private var model

    private struct TopicKey: Hashable { var project: String, name: String }
    private var topics: [TopicKey] {
        let shown = model.snapshot.tasks.filter { ListKind.columns.contains($0.list) && (model.project == nil || $0.project == model.project) }
        return Set(shown.compactMap { t in t.topic.map { TopicKey(project: t.project, name: $0) } }).sorted { ($0.project, $0.name) < ($1.project, $1.name) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 20) {
                Text("Board", tableName: "Shell", bundle: .cherry).font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                ScrollView(.horizontal) { HStack(spacing: 6) { ForEach(topics, id: \.self) { chip($0) } } }.scrollIndicators(.never)
            }
            .padding(.horizontal, 8)
            HStack(alignment: .top, spacing: 8) {
                ForEach(model.snapshot.columns(project: model.project, topic: model.topic), id: \.kind) { ColumnView(column: $0) }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.leading, 10).padding(.trailing, 16).padding(.top, 26).padding(.bottom, 14)
    }

    private func chip(_ t: TopicKey) -> some View {
        let on = model.topic == t.name
        return Button { model.topic = on ? nil : t.name } label: {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 3).fill(Color.topics[model.topicColor(t.project, t.name) % Color.topics.count]).frame(width: 10, height: 10)
                Text(t.name).font(.system(size: 13))
            }
            .foregroundStyle(on ? Color.black : Color.white)
            .padding(.horizontal, 11).frame(height: 30)
        }
        .buttonStyle(SoftButton(radius: 15, base: on ? 0.95 : 0.09))
        .accessibilityAddTraits(on ? .isSelected : [])
        .contextMenu { GroupEditMenu(project: t.project, feature: t.name) }
    }
}

private struct ColumnView: View {
    let column: Column
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(column.kind == .done ? String(localized: "Done, 7 days", table: "Shell", bundle: .cherry) : column.kind.title).fontWeight(.semibold)
                Spacer()
                Text("\(column.tasks.count)").foregroundStyle(Color.soft)
            }
            .font(.system(size: 14)).padding(.horizontal, 7)
            ScrollView {
                LazyVStack(spacing: 7) { ForEach(column.tasks) { CardView(task: $0) } }
            }
            .scrollIndicators(.never)
        }
        .padding(.horizontal, 7).padding(.top, 12).padding(.bottom, 7)
        .frame(minWidth: 150, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .pane(18, tint: column.kind == .needsYou ? Color.cherry.opacity(0.35) : nil)
        .dropDestination(for: String.self) { ids, _ in model.dropped(ids, on: column.kind) } // only Ready takes cards; see canMove
    }
    @Environment(AppModel.self) private var model
}

private struct CardView: View {
    let task: TaskItem
    @Environment(AppModel.self) private var model
    var body: some View {
        Button { model.openTask = task.id } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 4) {
                    Text(task.project).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 2)
                    if let topic = task.topic { TopicTag(project: task.project, topic: topic) }
                }
                Text(task.title).font(.system(size: 14)).lineLimit(4).multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    if task.running { LiveDot() }
                    Text(task.stuck ?? task.status).lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    Text(age(task.since, model.now)).monospacedDigit()
                }
                .font(.system(size: 12)).foregroundStyle(task.stuck == nil ? Color.soft : Color.amber)
                if let loop = task.loop, loop.looping {
                    Label(loop.drifting ? String(localized: "\(loop.reviews) reviews, new findings each time", table: "Shell", bundle: .cherry) : String(localized: "\(loop.reviews) reviews", table: "Shell", bundle: .cherry), systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 12)).foregroundStyle(Color.amber).lineLimit(1)
                        .accessibilityLabel(loop.shownSummary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SoftButton(radius: 13, base: 0.1))
        .draggable(task.id)
    }
}

/// The review loop as the Board shows it, in the app's language. `summary` and `reading` stay English: they go into the brief's prompt.
private extension ReviewLoop {
    var shownSummary: String {
        var parts = [String(localized: "\(reviews) reviews", table: "Shell", bundle: .cherry)]
        if sameCommit >= 2 { parts.append(String(localized: "\(sameCommit) on the same commit", table: "Shell", bundle: .cherry)) }
        if let repeated { parts.append(repeated ? String(localized: "some findings came back", table: "Shell", bundle: .cherry) : String(localized: "no finding came back", table: "Shell", bundle: .cherry)) }
        if asks > 0 { parts.append(String(localized: "\(asks) asks to you", table: "Shell", bundle: .cherry)) }
        let open = ledger.filter(\.isOpen).count, closed = ledger.filter { ["fixed", "withdrawn", "dropped"].contains($0.status) }.count
        if !ledger.isEmpty { parts.append(String(localized: "\(ledger.count) findings: \(closed) of them settled, \(open) open", table: "Shell", bundle: .cherry)) }
        return parts.joined(separator: ", ") + "."
    }

    var shownReading: String? {
        guard looping else { return nil }
        return drifting
            ? String(localized: "The reviewer keeps raising new findings instead of the same ones staying broken. Moving the rest to follow-ups is usually right.", table: "Shell", bundle: .cherry)
            : String(localized: "The same findings keep coming back, so the builder is not fixing them. Say what to change, or split the task.", table: "Shell", bundle: .cherry)
    }
}

struct TaskListView: View {
    let kind: ListKind, hint: String
    @Environment(AppModel.self) private var model
    var body: some View {
        let tasks = model.snapshot.tasks(in: kind, project: model.project)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title).font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text(tasks.isEmpty ? String(localized: "Nothing here.", table: "Shell", bundle: .cherry) : hint).foregroundStyle(Color.soft)
            }
            if !tasks.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(tasks) { t in
                            Button { model.openTask = t.id } label: {
                                HStack(spacing: 12) {
                                    Text(t.project).font(.system(size: 13, weight: .semibold)).frame(width: 90, alignment: .leading)
                                    if let topic = t.topic { TopicTag(project: t.project, topic: topic) }
                                    Text(t.title).lineLimit(1)
                                    Spacer()
                                    Text(age(t.since, model.now)).font(.system(size: 13)).foregroundStyle(Color.soft)
                                }
                                .padding(.horizontal, 14).frame(minHeight: 46)
                            }
                            .buttonStyle(SoftButton())
                        }
                    }
                    .padding(8)
                }
                .pane()
            }
        }
        .padding(.leading, 20).padding(.trailing, 30).padding(.vertical, 26)
    }
}

struct TaskDetail: View {
    let task: TaskItem
    @Environment(AppModel.self) private var model

    private var reached: Int {
        switch task.phase {
        case .done: 5
        case .approval: 4
        case .ci, .verifying: 3
        case .starting, .building, .deciding, .waiting: 2
        case .asking: task.pr == nil ? 2 : 3
        default:
            switch task.list {
            case .done: 5
            case .verifying: 3
            case .building: 2
            case .ready: 1
            default: 0
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 10) {
                    Text(task.project).font(.system(size: 13, weight: .semibold))
                    if let topic = task.topic { TopicTag(project: task.project, topic: topic, focusTip: true) }
                    Spacer()
                    Button(String(localized: "Close", table: "Common", bundle: .cherry)) { model.openTask = nil }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.title).font(.system(size: 22, weight: .semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if let repo = task.repo { Text(repo).foregroundStyle(Color.soft).textSelection(.enabled) }
                }
                if let stuck = task.stuck { Text(stuck).foregroundStyle(Color.amber).fontWeight(.medium) }
                if let loop = task.loop, loop.looping {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(loop.shownSummary).foregroundStyle(Color.amber).fontWeight(.medium)
                        if let reading = loop.shownReading { Text(reading).font(.system(size: 13)).foregroundStyle(Color.soft) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let last = task.lastActivity { Text("Last agent activity \(age(last, model.now)) ago", tableName: "Shell", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft) }
                if model.answered(task.id) {
                    Text("Your answer is on its way to the agents.", tableName: "Shell", bundle: .cherry).foregroundStyle(Color.soft)
                } else if task.list == .needsYou {
                    Button { model.pickedGroup = nil; model.pickedDecision = task.id; model.openTask = nil; model.screen = .decisions } label: { Text("See this decision", tableName: "Shell", bundle: .cherry).fontWeight(.semibold).frame(maxWidth: .infinity).padding(.vertical, 4) }
                        .buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.large).tint(Color.cherry)
                }
                FeatureMenu(task: task)
                progress
                if model.onCherry { CardExtras(task: task) }
                VStack(spacing: 8) {
                    if !model.onCherry { Button { model.open(task.url) } label: { Text("Open the card", tableName: "Shell", bundle: .cherry).frame(maxWidth: .infinity).padding(.vertical, 4) }.buttonStyle(.glass) }
                    if let pr = task.pr { Button { model.open(pr) } label: { Text("Open the pull request", tableName: "Shell", bundle: .cherry).frame(maxWidth: .infinity).padding(.vertical, 4) }.buttonStyle(.glass) }
                }
                .controlSize(.large)
            }
            .padding(CardPanelLayout.padding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 20))
        .frame(width: CardPanelLayout.width)
        .frame(maxHeight: .infinity)
        .background(Color.black.opacity(0.55), in: .rect(cornerRadius: 20)) // the board behind it would make text hard to read
        .pane()
        .dismissOnOutsideClick(
            id: "task-detail",
            isPresented: { model.task(model.openTask) != nil && !model.featureOpen && !model.addingProject },
            kind: .overlay,
            zOrder: PanelLayer.taskDetail
        ) {
            model.openTask = nil
        }
        .onAppear { model.loadDetails(task.id) }
        .onChange(of: task.id) { _, id in model.loadDetails(id) }
    }

    private var progress: some View {
        let steps = [String(localized: "Questions settled", table: "Shell", bundle: .cherry), String(localized: "Ready to start", table: "Shell", bundle: .cherry), String(localized: "Built", table: "Shell", bundle: .cherry), String(localized: "Reviewed by a second model", table: "Shell", bundle: .cherry), String(localized: "Merged", table: "Shell", bundle: .cherry)]
        return VStack(alignment: .leading, spacing: 10) {
            Text("Progress", tableName: "Shell", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            ForEach(Array(steps.enumerated()), id: \.offset) { i, name in
                HStack(spacing: 10) {
                    Circle().fill(i < reached ? Color.white : Color.clear).overlay { Circle().strokeBorder(i < reached ? Color.white : i == reached ? Color.live : Color.white.opacity(0.4), lineWidth: 2) }.frame(width: 10, height: 10)
                    Text(name).foregroundStyle(i <= reached ? Color.white : Color.soft)
                    Spacer()
                    Text(i < reached ? String(localized: "Done", table: "Shell", bundle: .cherry) : i == reached ? task.status : "").font(.system(size: 13)).foregroundStyle(Color.soft)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// On Cherry Flow cards have no web page, so the panel shows the card's text and comments, and takes a comment or a move.
private struct CardExtras: View {
    let task: TaskItem
    @Environment(AppModel.self) private var model

    var body: some View {
        let busy = model.busyCards.contains(task.id)
        let draft = model.commentDrafts[task.id] ?? ""
        VStack(alignment: .leading, spacing: 14) {
            let moves = model.moves(for: task)
            if !moves.isEmpty {
                // Wraps onto more rows when the labels don't fit on one, so no label is cut (CF-313).
                FlowLayout(spacing: 8) {
                    ForEach(moves, id: \.self) { kind in
                        Button(String(localized: "Move to \(kind.title)", table: "Shell", bundle: .cherry)) { model.move(task, to: kind) }.buttonStyle(.glass).disabled(busy).fixedSize()
                    }
                }
            }
            if let d = model.details[task.id] {
                if !d.desc.isEmpty {
                    DisclosureGroup(String(localized: "The card", table: "Shell", bundle: .cherry)) {
                        Text(d.desc).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }
                }
                if let problem = d.problem { Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber) }
                ForEach(Array(d.comments.prefix(8).enumerated()), id: \.offset) { _, c in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(age(c.at, model.now)) ago", tableName: "Shell", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
                        Text(c.text).font(.system(size: 13)).lineLimit(6).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let stage = model.book.waitingStage(card: task.id) { StageHandoff(deliverable: stage) } else {
                TextField(String(localized: "Comment, e.g. override: keep the old API", table: "Shell", bundle: .cherry), text: Binding(get: { model.commentDrafts[task.id] ?? "" }, set: { model.commentDrafts[task.id] = $0 }), axis: .vertical)
                    .lineLimit(2...6).textFieldStyle(.roundedBorder)
                Button(String(localized: "Add comment", table: "Shell", bundle: .cherry)) { model.comment(on: task.id) }
                    .buttonStyle(.glass).disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}
