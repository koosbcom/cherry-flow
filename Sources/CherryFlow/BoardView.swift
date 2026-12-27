import CherryCore
import SwiftUI

struct BoardView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let selection = model.boardSelection
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 20) {
                Text("Board", tableName: "Shell", bundle: .cherry).font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                ScrollView(.horizontal) { HStack(spacing: 6) { ForEach(selection.topics, id: \.self) { chip($0) } } }.scrollIndicators(.never)
            }
            .padding(.horizontal, 8)
            HStack(alignment: .top, spacing: 8) {
                ForEach(selection.columns, id: \.kind) { ColumnView(column: $0) }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.leading, 10).padding(.trailing, 16).padding(.top, 26).padding(.bottom, 14)
        .transaction(value: selection.project) { $0.animation = nil }
    }

    private func chip(_ t: BoardProjection.Topic) -> some View {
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
                    if task.running { LiveDot(animated: false) }
                    // A failed preparation wraps freely so the retry time is never cut off.
                    Text(task.boardLine).lineLimit(task.groomFailure == nil ? 2 : nil).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: task.groomFailure != nil)
                    Spacer(minLength: 4)
                    BoardCardAge(since: task.since).monospacedDigit()
                }
                .font(.system(size: 12)).foregroundStyle(task.stuck == nil && task.cloneFailureCause == nil ? Color.soft : Color.amber)
                if let cause = task.cloneFailureCause {
                    Text(verbatim: cause).font(.system(size: 12)).foregroundStyle(Color.soft)
                        .lineLimit(3).multilineTextAlignment(.leading)
                }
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
        .boardPerfID("perf-card|\(task.project)|\(task.id)")
        .draggable(task.id)
    }
}

// Only the timestamp needs to update when the clock changes.
private struct BoardCardAge: View {
    let since: Date?
    @Environment(AppModel.self) private var model

    var body: some View { Text(age(since, model.now)) }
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
        let isBacklog = kind == .backlog
        let emptyBacklog = isBacklog && tasks.isEmpty
        VStack(alignment: .leading, spacing: 16) {
            if isBacklog {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(kind.title).font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                        if emptyBacklog {
                            Text("The backlog is empty. Ideas and work waiting on someone else show up here.", tableName: "Shell", bundle: .cherry).foregroundStyle(Color.soft)
                        } else {
                            Text(hint).foregroundStyle(Color.soft)
                        }
                    }
                    Spacer()
                    if emptyBacklog {
                        Button { model.screen = .board } label: { Text("Open the board", tableName: "Shell", bundle: .cherry) }
                            .buttonStyle(.glass).controlSize(.large)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(kind.title).font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Text(tasks.isEmpty ? String(localized: "Nothing here.", table: "Shell", bundle: .cherry) : hint).foregroundStyle(Color.soft)
                }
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
            } else if emptyBacklog {
                BacklogEmptyView()
            }
        }
        .frame(maxWidth: isBacklog ? .infinity : nil, maxHeight: isBacklog ? .infinity : nil, alignment: .topLeading)
        .padding(.leading, 20).padding(.trailing, 30).padding(.vertical, 26)
    }
}

/// CF-495: fills the empty Backlog screen with real project board counts and 7-day completions.
private struct BacklogEmptyView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let summary = BacklogSummary(snapshot: model.snapshot, project: model.project, now: model.now)
        let scope = model.project ?? String(localized: "All projects", table: "Shell", bundle: .cherry)
        let doneCount = summary.lists.first { $0.kind == .done }?.count ?? 0
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryStrip(scope: scope, summary: summary, doneCount: doneCount)
                HStack(alignment: .top, spacing: 14) {
                    listChartPane(summary: summary)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    dailyDonePane(summary: summary)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(still ? nil : .cherrySpring, value: model.project)
    }

    private func summaryStrip(scope: String, summary: BacklogSummary, doneCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: scope).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.soft)
            HStack(spacing: 16) {
                metric(value: summary.totalOnBoard, label: String(localized: "On the board", table: "Shell", bundle: .cherry), tint: Color.white)
                metric(value: summary.runningCount, label: String(localized: "Running", table: "Shell", bundle: .cherry), tint: summary.runningCount > 0 ? Color.live : Color.white, live: summary.runningCount > 0)
                metric(value: summary.needsYouCount, label: String(localized: "Needs you", table: "Shell", bundle: .cherry), tint: summary.needsYouCount > 0 ? Color.cherryLight : Color.white)
                metric(value: doneCount, label: String(localized: "Done, 7 days", table: "Shell", bundle: .cherry), tint: Color.white)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pane()
    }

    private func metric(value: Int, label: String, tint: Color, live: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if live { LiveDot() }
                Text(verbatim: "\(value)").font(.system(size: 32, weight: .semibold)).monospacedDigit().foregroundStyle(tint).contentTransition(.numericText())
            }
            Text(verbatim: label).font(.system(size: 13)).foregroundStyle(Color.soft).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func listChartPane(summary: BacklogSummary) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Cards by list", tableName: "Shell", bundle: .cherry).font(.system(size: 17, weight: .semibold))
                Spacer()
                Text("\(summary.totalOnBoard) cards", tableName: "Shell", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft).monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 11) {
                ForEach(summary.lists, id: \.kind) { item in
                    let label = item.kind == .done ? String(localized: "Done, 7 days", table: "Shell", bundle: .cherry) : item.kind.title
                    let countText = String(localized: "\(item.count) cards", table: "Shell", bundle: .cherry)
                    HStack(spacing: 12) {
                        Text(verbatim: label).font(.system(size: 13)).foregroundStyle(item.count > 0 ? Color.white : Color.soft).frame(width: 132, alignment: .leading).lineLimit(1)
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.08))
                                if item.count > 0 {
                                    Capsule().fill(barColor(for: item.kind)).frame(width: max(8, g.size.width * item.fraction))
                                }
                            }
                        }
                        .frame(height: 10)
                        .accessibilityHidden(true)
                        Text(verbatim: "\(item.count)").font(.system(size: 13, weight: .semibold)).monospacedDigit().foregroundStyle(item.count > 0 ? Color.white : Color.soft).frame(width: 30, alignment: .trailing)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(verbatim: "\(label): \(countText)"))
                }
            }
            if summary.totalOnBoard == 0 {
                Text("No cards on the board yet.", tableName: "Shell", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .pane()
    }

    private func dailyDonePane(summary: BacklogSummary) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Done, last 7 days", tableName: "Shell", bundle: .cherry).font(.system(size: 17, weight: .semibold))
                Spacer()
                Text("\(summary.doneRecentTotal) cards", tableName: "Shell", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft).monospacedDigit()
            }
            HStack(alignment: .bottom, spacing: 10) {
                ForEach(Array(summary.dailyDone.enumerated()), id: \.element.date) { index, day in
                    let isToday = index == summary.dailyDone.count - 1
                    let dayShort = day.date.formatted(.dateTime.weekday(.abbreviated))
                    let dayFull = day.date.formatted(date: .abbreviated, time: .omitted)
                    let countText = String(localized: "\(day.count) cards", table: "Shell", bundle: .cherry)
                    VStack(spacing: 6) {
                        Text(verbatim: day.count > 0 ? "\(day.count)" : " ").font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(isToday ? Color.white : Color.soft)
                        GeometryReader { g in
                            ZStack(alignment: .bottom) {
                                RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.06))
                                if day.count > 0 {
                                    RoundedRectangle(cornerRadius: 6).fill(isToday ? Color.live : Color.white.opacity(0.75)).frame(height: max(8, g.size.height * day.fraction))
                                }
                            }
                        }
                        .frame(height: 122)
                        .accessibilityHidden(true)
                        Text(verbatim: dayShort).font(.system(size: 12, weight: isToday ? .semibold : .regular)).foregroundStyle(isToday ? Color.white : Color.soft).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(verbatim: "\(dayFull): \(countText)"))
                }
            }
            if summary.doneRecentTotal == 0 {
                Text("No finished tasks in the last 7 days.", tableName: "Shell", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
            } else if let c = model.cycle {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Median time to complete", tableName: "Shell", bundle: .cherry)
                    Spacer(minLength: 4)
                    Text(verbatim: duration(c.median)).foregroundStyle(Color.white)
                    Text(verbatim: "·")
                    Text("Last 30 days", tableName: "Shell", bundle: .cherry)
                }
                .font(.system(size: 12)).foregroundStyle(Color.soft)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .pane()
    }

    private func barColor(for kind: ListKind) -> Color {
        switch kind {
        case .needsYou: Color.live
        case .building, .verifying: Color.cherryLight
        case .done: Color.white
        default: Color.white.opacity(0.6)
        }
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
                    Button(String(localized: "Close", table: "Common", bundle: .cherry)) { model.openTask = nil }
                        .buttonStyle(.glass).keyboardShortcut(.cancelAction).boardPerfID("perf-close")
                }
                VStack(alignment: .leading, spacing: 6) {
                    // CF-596: the card's id as stored, on its own line so the header keeps its space; selectable to paste into a chat or a comment.
                    Text(verbatim: task.id).font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Color.soft).textSelection(.enabled)
                    Text(task.title).font(.system(size: 22, weight: .semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    let headerRepos = model.displayedCardRepos(for: task)
                    if !headerRepos.isEmpty {
                        Text(verbatim: headerRepos.joined(separator: ", ")).foregroundStyle(Color.soft).textSelection(.enabled)
                    }
                }
                if let warning = task.dependencyWarning { Text(warning).foregroundStyle(Color.amber).fontWeight(.medium) }
                if let stuck = task.stuck { Text(stuck).foregroundStyle(Color.amber).fontWeight(.medium) }
                if let failure = task.groomFailure, task.status != failure { Text(task.status).foregroundStyle(Color.soft) }
                if let reason = task.groomFailureReason {
                    Text(verbatim: reason).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let cause = task.cloneFailureCause {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(task.status).foregroundStyle(Color.amber).fontWeight(.medium)
                        Text(verbatim: cause).textSelection(.enabled)
                        Text("The dispatcher will retry automatically.", tableName: "Shell", bundle: .cherry).foregroundStyle(Color.soft)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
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
                } else if task.list == .needsYou, let approval = model.singlePRApproval(task.id) {
                    SinglePRHandoff(approval: approval)
                } else if task.list == .needsYou {
                    Button { model.pickedGroup = nil; model.pickedDecision = task.id; model.openTask = nil; model.screen = .decisions } label: { Text("See this decision", tableName: "Shell", bundle: .cherry).fontWeight(.semibold).frame(maxWidth: .infinity).padding(.vertical, 4) }
                        .buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.large).tint(Color.cherry)
                }
                if let context = model.agentChatContext(for: task) {
                    AgentChatView(context: context).id([context.socket, context.card])
                }
                FeatureMenu(task: task)
                CardRelationsSection(task: task)
                progress
                if model.onCherry { CardExtras(task: task) }
                VStack(spacing: 8) {
                    if !model.onCherry, !(task.list == .needsYou && model.singlePRApproval(task.id) != nil) { Button { model.open(task.url) } label: { Text("Open the card", tableName: "Shell", bundle: .cherry).frame(maxWidth: .infinity).padding(.vertical, 4) }.buttonStyle(.glass) }
                    if let pr = task.pr { Button { model.open(pr) } label: { Text("Open the pull request", tableName: "Shell", bundle: .cherry).frame(maxWidth: .infinity).padding(.vertical, 4) }.buttonStyle(.glass) }
                }
                .controlSize(.large)
            }
            .padding(CardPanelLayout.padding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 20))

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
            if task.list == .ready || !moves.isEmpty {
                // Wraps onto more rows when the labels don't fit on one, so no label is cut (CF-313).
                FlowLayout(spacing: 8) {
                    if task.list == .ready {
                        Button(String(localized: "Start task", table: "Shell", bundle: .cherry)) { model.startReadyTask(task) }
                            .buttonStyle(.glass).disabled(busy).fixedSize()
                    }
                    ForEach(moves, id: \.self) { kind in
                        Button(String(localized: "Move to \(kind.title)", table: "Shell", bundle: .cherry)) { model.move(task, to: kind) }.buttonStyle(.glass).disabled(busy).fixedSize()
                    }
                }
            }
            if let desc = model.detailDescription(task.id), !desc.isEmpty {
                DisclosureGroup(String(localized: "The card", table: "Shell", bundle: .cherry)) {
                    Text(desc).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                }
                .boardPerfID("perf-description|\(task.id)")
            }
            if let d = model.panelComments(task.id) {
                if let problem = d.problem { Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber) }
                if BoardPerf.active, d.hasReadComments || d.problem != nil {
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityLabel(Text(verbatim: "Comments"))
                        .accessibilityIdentifier("perf-comments|\(task.id)|\(d.problem == nil ? d.comments.count : -1)")
                }
                ForEach(Array(d.comments.prefix(8).enumerated()), id: \.offset) { _, c in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(age(c.at, model.now)) ago", tableName: "Shell", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
                        Text(c.text).font(.system(size: 13)).lineLimit(6).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if task.list == .needsYou, model.singlePRApproval(task.id) != nil {
                // CF-607: approved on the deliverable (the handoff above), so no free reply here.
            } else if let stage = model.book.waitingStage(card: task.id) { StageHandoff(deliverable: stage) } else {
                TextField(String(localized: "Comment, e.g. override: keep the old API", table: "Shell", bundle: .cherry), text: Binding(get: { model.commentDrafts[task.id] ?? "" }, set: { model.commentDrafts[task.id] = $0 }), axis: .vertical)
                    .lineLimit(2...6).textFieldStyle(.roundedBorder)
                Button(String(localized: "Add comment", table: "Shell", bundle: .cherry)) { model.comment(on: task.id) }
                    .buttonStyle(.glass).disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}
