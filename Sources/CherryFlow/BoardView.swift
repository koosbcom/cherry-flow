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
                Text("Board").font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                ScrollView(.horizontal) { HStack(spacing: 6) { ForEach(topics, id: \.self) { chip($0) } } }.scrollIndicators(.never)
                if model.onCherry { Button("New task") { model.newTaskOpen = true }.buttonStyle(.glass).keyboardShortcut(model.featureOpen ? nil : KeyboardShortcut("n", modifiers: .command)) }
                NewFeatureButtons()
            }
            .padding(.horizontal, 8)
            HStack(alignment: .top, spacing: 8) {
                ForEach(model.snapshot.columns(project: model.project, topic: model.topic), id: \.kind) { ColumnView(column: $0) }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.leading, 10).padding(.trailing, 16).padding(.top, 26).padding(.bottom, 14)
        .sheet(isPresented: Binding(get: { model.newTaskOpen }, set: { model.newTaskOpen = $0 })) { NewTaskView().environment(model) }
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
    }
}

private struct ColumnView: View {
    let column: Column
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(column.kind == .done ? "Done, 7 days" : column.kind.rawValue).fontWeight(.semibold)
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
            }
            .padding(.horizontal, 10).padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SoftButton(radius: 13, base: 0.1))
        .draggable(task.id)
    }
}

struct TaskListView: View {
    let kind: ListKind, hint: String
    @Environment(AppModel.self) private var model
    var body: some View {
        let tasks = model.snapshot.tasks(in: kind, project: model.project)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.rawValue).font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text(tasks.isEmpty ? "Nothing here." : hint).foregroundStyle(Color.soft)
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
                    if let topic = task.topic { TopicTag(project: task.project, topic: topic) }
                    Spacer()
                    Button("Close") { model.openTask = nil }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.title).font(.system(size: 22, weight: .semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if let repo = task.repo { Text(repo).foregroundStyle(Color.soft).textSelection(.enabled) }
                }
                if let stuck = task.stuck { Text(stuck).foregroundStyle(Color.amber).fontWeight(.medium) }
                if let last = task.lastActivity { Text("Last agent activity \(age(last, model.now)) ago").font(.system(size: 13)).foregroundStyle(Color.soft) }
                if model.answered(task.id) {
                    Text("Your answer is on its way to the agents.").foregroundStyle(Color.soft)
                } else if task.list == .needsYou {
                    Button { model.pickedGroup = nil; model.pickedDecision = task.id; model.openTask = nil; model.screen = .decisions } label: { Text("See this decision").fontWeight(.semibold).frame(maxWidth: .infinity).padding(.vertical, 4) }
                        .buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.large).tint(Color.cherry)
                }
                FeatureMenu(task: task)
                progress
                if model.onCherry { CardExtras(task: task) }
                VStack(spacing: 8) {
                    if !model.onCherry { Button { model.open(task.url) } label: { Text("Open the card").frame(maxWidth: .infinity).padding(.vertical, 4) }.buttonStyle(.glass) }
                    if let pr = task.pr { Button { model.open(pr) } label: { Text("Open the pull request").frame(maxWidth: .infinity).padding(.vertical, 4) }.buttonStyle(.glass) }
                }
                .controlSize(.large)
            }
            .padding(24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 20))
        .frame(width: 410)
        .frame(maxHeight: .infinity)
        .background(Color.black.opacity(0.55), in: .rect(cornerRadius: 20)) // the board behind it would make text hard to read
        .pane()
        .onAppear { model.loadDetails(task.id) }
        .onChange(of: task.id) { _, id in model.loadDetails(id) }
    }

    private var progress: some View {
        let steps = ["Questions settled", "Ready to start", "Built", "Reviewed by a second model", "Merged"]
        return VStack(alignment: .leading, spacing: 10) {
            Text("Progress").font(.system(size: 14, weight: .semibold))
            ForEach(Array(steps.enumerated()), id: \.offset) { i, name in
                HStack(spacing: 10) {
                    Circle().fill(i < reached ? Color.white : Color.clear).overlay { Circle().strokeBorder(i < reached ? Color.white : i == reached ? Color.live : Color.white.opacity(0.4), lineWidth: 2) }.frame(width: 10, height: 10)
                    Text(name).foregroundStyle(i <= reached ? Color.white : Color.soft)
                    Spacer()
                    Text(i < reached ? "Done" : i == reached ? task.status : "").font(.system(size: 13)).foregroundStyle(Color.soft)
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
                HStack(spacing: 8) {
                    ForEach(moves, id: \.self) { kind in
                        Button("Move to \(kind.rawValue)") { model.move(task, to: kind) }.buttonStyle(.glass).disabled(busy)
                    }
                }
            }
            if let d = model.details[task.id] {
                if !d.desc.isEmpty {
                    DisclosureGroup("The card") {
                        Text(d.desc).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }
                }
                if let problem = d.problem { Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber) }
                ForEach(Array(d.comments.prefix(8).enumerated()), id: \.offset) { _, c in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(age(c.at, model.now)) ago").font(.system(size: 12)).foregroundStyle(Color.soft)
                        Text(c.text).font(.system(size: 13)).lineLimit(6).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            TextField("Comment, e.g. override: keep the old API", text: Binding(get: { model.commentDrafts[task.id] ?? "" }, set: { model.commentDrafts[task.id] = $0 }), axis: .vertical)
                .lineLimit(2...6).textFieldStyle(.roundedBorder)
            Button("Add comment") { model.comment(on: task.id) }
                .buttonStyle(.glass).disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}

/// Typed by the user, optionally drafted by a helper. Created as the user, in To Do or Backlog.
struct NewTaskView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var repo = ""
    @State private var project = ""
    @State private var list = ListKind.toDo
    @State private var request = ""
    @State private var title = ""
    @State private var desc = ""
    @State private var creating = false

    var body: some View {
        let draft = model.taskDraft
        let asked = request.trimmingCharacters(in: .whitespacesAndNewlines)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("New task").font(.system(size: 22, weight: .semibold))
                Picker("Repo", selection: $repo) { ForEach(model.taskRepos, id: \.self) { Text($0).tag($0) } }
                TextField("Project, as in the title", text: $project).textFieldStyle(.roundedBorder)
                Picker("List", selection: $list) { Text("To Do").tag(ListKind.toDo); Text("Backlog").tag(ListKind.backlog) }.pickerStyle(.segmented)
                Text("What should happen? A helper can turn a few lines into the card.").foregroundStyle(Color.soft)
                TextEditor(text: $request).font(.system(size: 14)).frame(minHeight: 70).scrollContentBackground(.hidden).padding(6).background(Color.white.opacity(0.06), in: .rect(cornerRadius: 8))
                HStack(spacing: 10) {
                    Button(draft.working ? "Drafting…" : "Draft with a helper") { model.draftTask(project: project, repo: repo, request: request) }
                        .buttonStyle(.glass).disabled(draft.working || repo.isEmpty || project.isEmpty || asked.isEmpty)
                    if draft.working { ProgressView().controlSize(.small) }
                }
                if let problem = draft.problem { Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).textSelection(.enabled) }
                TextField("Title, e.g. [\(project.isEmpty ? "Project" : project)] what changes", text: $title).textFieldStyle(.roundedBorder)
                TextEditor(text: $desc).font(.system(size: 13, design: .monospaced)).frame(minHeight: 220).scrollContentBackground(.hidden).padding(6).background(Color.white.opacity(0.06), in: .rect(cornerRadius: 8))
                HStack {
                    Button("Cancel") { model.forgetDraft(); dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(creating ? "Creating…" : "Create in \(list.rawValue)") {
                        creating = true
                        Task {
                            if await model.createTask(title: title, desc: desc, in: list) { dismiss() }
                            creating = false
                        }
                    }
                    .buttonStyle(.glassProminent).tint(Color.cherry).disabled(creating || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(24)
        }
        .frame(width: 640, height: 720)
        .onAppear { if repo.isEmpty { repo = model.taskRepos.first ?? "" }; if project.isEmpty { project = model.project(of: repo) ?? "" } }
        .onChange(of: repo) { _, r in if let p = model.project(of: r) { project = p } }
        .onChange(of: model.taskDraft) { _, d in if !d.title.isEmpty { title = d.title; desc = d.desc } }
    }
}
