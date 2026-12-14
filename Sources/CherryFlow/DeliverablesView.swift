import CherryCore
import SwiftUI

struct DeliverablesView: View {
    @Environment(AppModel.self) private var model
    @State private var form: Deliverable?
    @State private var showShipped = false

    var body: some View {
        let all = model.deliverables
        let open = all.filter { !$0.shipped }, shipped = all.filter(\.shipped)
        let current = all.first { $0.id == model.pickedDeliverable } ?? open.first ?? all.first
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("Deliverables").font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("New deliverable…") { form = Deliverable(project: model.project ?? model.snapshot.projects.first ?? "", feature: "", name: "") }
                    .buttonStyle(.glass).controlSize(.large).disabled(!model.canEditDeliverables)
            }
            if let current {
                HStack(alignment: .top, spacing: 22) {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(open) { row($0, on: $0.id == current.id) }
                            // Step 13: shipped ones leave the list, folded at the bottom.
                            if !shipped.isEmpty {
                                DisclosureGroup(isExpanded: $showShipped) {
                                    ForEach(shipped) { row($0, on: $0.id == current.id) }
                                } label: {
                                    Text("Shipped (\(shipped.count))").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.soft)
                                }
                                .padding(.horizontal, 13).padding(.top, open.isEmpty ? 0 : 10)
                            }
                        }
                    }
                    .frame(width: 290)
                    DeliverableDetail(deliverable: current) { form = current }.id(current.id)
                }
            } else {
                VStack(spacing: 10) {
                    Text("No deliverables yet").font(.system(size: 28, weight: .semibold))
                    Text("A deliverable is a finished feature you can open and use. Describe it now, and Cherry Flow shows it to you when all its tasks are done.")
                        .foregroundStyle(Color.soft).multilineTextAlignment(.center).frame(maxWidth: 460)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.leading, 20).padding(.trailing, 30).padding(.vertical, 26)
        .sheet(item: $form) { DeliverableForm(original: $0).environment(model).preferredColorScheme(.dark) }
    }

    private func row(_ d: Deliverable, on: Bool) -> some View {
        Button { model.pickedDeliverable = d.id } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(d.name).fontWeight(.semibold).lineLimit(2).multilineTextAlignment(.leading)
                HStack(spacing: 8) { Text(d.project).font(.system(size: 12)).foregroundStyle(Color.soft); TopicTag(project: d.project, topic: d.feature) }
                StatusLine(deliverable: d)
            }
            .padding(.horizontal, 13).padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SoftButton(radius: 14, base: on ? 0.15 : 0))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The status in words, with a bar for the cards that are done.
private struct StatusLine: View {
    let deliverable: Deliverable
    /// The plan, when the caller built it already.
    var plan: TestPlan? = nil
    @Environment(AppModel.self) private var model
    var body: some View {
        let p = deliverable.progress, status = deliverable.status
        // Step 13b: a stuck deliverable says so in its status line, in amber.
        let stuck: String? = switch model.stall(deliverable) {
        case .needsMerge(_, let pr)?: "Needs your merge: PR #\(pr.lastPathComponent)"
        case .quiet(let since, _, _)?: stuckFor(since, now: Date())
        case nil: nil
        }
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(stuck ?? testing ?? deliverable.stageLine ?? status.rawValue).fontWeight(.medium).foregroundStyle(stuck != nil ? Color.amber : status == .ready ? Color.cherryLight : status == .waitingForYou ? Color.amber : Color.white)
                Spacer(minLength: 6)
                Text(p.all == 0 ? "no cards" : "\(p.done) of \(p.all) done\(p.needYou > 0 ? ", \(p.needYou) need you" : "")").foregroundStyle(Color.soft)
            }
            .font(.system(size: 12))
            Capsule().fill(Color.white.opacity(0.14)).frame(height: 4)
                .overlay(alignment: .leading) { GeometryReader { g in Capsule().fill(Color.live).frame(width: p.all == 0 ? 0 : g.size.width * CGFloat(p.done) / CGFloat(p.all)) } }
                .accessibilityHidden(true)
        }
    }

    /// Step 12: "Test on staging: 1 of 3" while a stage waits for his results.
    private var testing: String? {
        let plan = self.plan ?? model.testPlan(deliverable)
        guard plan.phase == .testing, !plan.items.isEmpty else { return nil }
        return "Test \(testPlace(plan)): \(checkedCount(deliverable.testRun, plan)) of \(plan.items.count)"
    }
}

private struct DeliverableDetail: View {
    let deliverable: Deliverable
    let edit: () -> Void
    @Environment(AppModel.self) private var model
    @State private var removing = false
    @Environment(\.accessibilityReduceMotion) private var still

    private var d: Deliverable { deliverable }

    var body: some View {
        let plan = model.testPlan(d)
        // Step 12: while he tests, the panel replaces How to try it, the verdict and the raw stage note.
        let panel = plan.phase == .testing
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 10) {
                        Text(d.project).font(.system(size: 13, weight: .semibold)).contextMenu { GroupEditMenu(project: d.project) }
                        TopicTag(project: d.project, topic: d.feature).contextMenu { GroupEditMenu(project: d.project, feature: d.feature) }
                        Spacer()
                        Button("Edit", action: edit).buttonStyle(.glass).disabled(!model.canEditDeliverables)
                        Button("Delete") { removing = true }.buttonStyle(.glass)
                    }
                    Text(d.name).font(.system(size: 28, weight: .semibold)).tracking(-0.4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if !d.promise.isEmpty { Text(d.promise).font(.system(size: 16)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                    TestPanel(deliverable: d, plan: plan) { id in withAnimation(Motion.a(Motion.move, still)) { proxy.scrollTo(TestPanel.rowID(id), anchor: .top) } }
                    StatusLine(deliverable: d, plan: plan).frame(maxWidth: 420)
                    if d.stuck?.trouble == .pinsDiffer { PinsChoice(deliverable: d) }
                    if let stall = model.stall(d) { StuckPanel(deliverable: d, stall: stall) }
                    if !d.stages.isEmpty { StageRows(deliverable: d, showNote: !panel) }
                    if let line = model.estimateLine(d) { Text(line).font(.system(size: 13)).foregroundStyle(Color.soft) }
                    ForEach(d.hints, id: \.self) { Text($0).font(.system(size: 14, weight: .medium)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
                    if let c = d.complaint { ComplaintView(deliverable: d, complaint: c) }
                    // Step 12c: once there are scenarios, the panel or its preview says how to try it; the free text goes.
                    if !panel && plan.items.isEmpty {
                        HowToTry(deliverable: d)
                        if d.status == .ready { Verdict(deliverable: d) }
                    }
                    if d.status == .accepted {
                        HStack(spacing: 12) {
                            Text("Shipped\(d.acceptedAt.map { " on " + $0.formatted(date: .abbreviated, time: .omitted) } ?? "")\(d.stages.isEmpty ? "" : ": " + acceptedText(d))").foregroundStyle(Color.soft)
                            Button("Reopen") { model.reopen(d.id) }.buttonStyle(.glass)
                        }
                        if !d.howToOpen.isEmpty { HowToOpen(notes: d.howToOpen) }
                    }
                    cards
                }
                .padding(.horizontal, 34).padding(.vertical, 30)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 24))
        .pane(24)
        .confirmationDialog("Delete \(d.name)?", isPresented: $removing) {
            Button("Delete", role: .destructive) { model.removeDeliverable(d.id) }
        } message: { Text("Its text and your answers are gone. The cards stay as they are.") }
    }

    private var cards: some View {
        let order: [CardStage] = [.needsYou, .moving, .resting, .done, .dropped]
        let sorted = d.cards.sorted { a, b in (order.firstIndex(of: a.value.stage) ?? 0, a.value.title) < (order.firstIndex(of: b.value.stage) ?? 0, b.value.title) }
        return VStack(alignment: .leading, spacing: 4) {
            Text("Cards").font(.system(size: 14, weight: .semibold)).padding(.bottom, 4)
            ForEach(sorted, id: \.key) { id, c in
                Button { if model.task(id) != nil { model.openTask = id } else { model.open(URL(string: "https://trello.com/c/\(c.shortLink)")!) } } label: {
                    HStack(spacing: 10) {
                        Text(c.title).lineLimit(1).foregroundStyle(c.stage == .dropped ? Color.soft : Color.white)
                        if id == d.rollout { Text("Rollout").font(.system(size: 12, weight: .semibold)).padding(.horizontal, 7).padding(.vertical, 2).background(Color.white.opacity(0.16), in: .capsule) }
                        Spacer(minLength: 8)
                        Text(name(c)).font(.system(size: 13)).foregroundStyle(c.stage == .needsYou ? Color.amber : Color.soft)
                    }
                    .padding(.horizontal, 12).frame(minHeight: 36)
                }
                .buttonStyle(SoftButton(radius: 10, base: 0.04))
            }
        }
    }

    private func name(_ c: SeenCard) -> String {
        switch c.stage {
        case .done: "Done"
        case .dropped: "Does not count"
        case .needsYou: "Needs you"
        case .moving: c.started ? "Being worked on" : "Can start"
        case .resting: c.started ? "Not moving" : "Not started"
        }
    }
}

/// The link and the steps. What a helper wrote says so until it is confirmed.
private struct HowToTry: View {
    let deliverable: Deliverable
    @Environment(AppModel.self) private var model

    var body: some View {
        let d = deliverable, suggested = !d.suggested.isDisjoint(with: ["link", "steps"])
        if d.url != nil || !d.steps.isEmpty || d.status == .ready {
            VStack(alignment: .leading, spacing: 10) {
                Text("How to try it").font(.system(size: 14, weight: .semibold))
                if !d.steps.isEmpty { Text(d.steps).font(.system(size: 15)).lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                if let url = d.url { Text(url.absoluteString).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled).lineLimit(2) }
                if suggested {
                    HStack(spacing: 10) {
                        Text("Suggested by a helper. Check the address before you open it.").font(.system(size: 13)).foregroundStyle(Color.amber)
                        Button("It is right") { model.confirmSuggestions(d.id) }.buttonStyle(.glass)
                    }
                }
                if d.status == .ready {
                    if model.starting.contains(d.id) || d.job?.kind == .finish { Waiting(text: "A helper is looking for the link and the steps") }
                    else if d.url == nil || d.steps.isEmpty { Button("Ask a helper for what is missing") { model.askToFinish(d.id) }.buttonStyle(.glass) }
                }
                if d.complaint == nil, let problem = model.jobProblems[d.id] { Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }
}

private struct Waiting: View {
    let text: String
    var body: some View { HStack(spacing: 10) { ProgressView().controlSize(.small); Text(text).font(.system(size: 13)).foregroundStyle(Color.soft) } }
}

/// What the user found wrong, and the card that fixes it.
private struct ComplaintView: View {
    let deliverable: Deliverable, complaint: Deliverable.Complaint
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What you found").font(.system(size: 14, weight: .semibold))
            Text(complaint.text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if let fix = complaint.fix {
                Text("Fix card").font(.system(size: 14, weight: .semibold)).padding(.top, 4)
                ScrollView { Text(fix).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 220)
                HStack(spacing: 10) {
                    Button("Copy the card") { model.copy(fix) }.buttonStyle(.glass).controlSize(.large)
                    Text(deliverable.stages.isEmpty || !model.onCherry ? "Create it on Trello with the feature \(deliverable.feature). It joins by itself." : "Cherry Flow put it in To Do. When it is done, the stages start again from the first one.").font(.system(size: 13)).foregroundStyle(Color.soft)
                }
            } else if model.starting.contains(deliverable.id) || deliverable.job?.kind == .fix {
                Waiting(text: "A helper is looking for the cause and writes the fix card")
            } else {
                if let problem = model.jobProblems[deliverable.id] { Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
                Button("Ask a helper to write the fix card") { model.askForFix(deliverable.id) }.buttonStyle(.glass)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 16))
    }
}

/// Open it, then say whether it is good.
private struct Verdict: View {
    let deliverable: Deliverable
    @Environment(AppModel.self) private var model
    @State private var writing = false
    @State private var text = ""

    private var problem: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if let url = model.openURL(deliverable) {
                    Button { model.open(url) } label: { Text("Open it").font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 5) }
                        .buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(Color.cherry)
                }
                Button(deliverable.awaiting.map { "Approve \($0.kind.rawValue)" } ?? "It's good") { model.accept(deliverable.id) }.buttonStyle(.glass)
                Button("Something's wrong") { writing = true }.buttonStyle(.glass)
            }
            .controlSize(.large)
            if writing {
                HStack(spacing: 8) {
                    TextField("What did you see, and what did you expect?", text: $text, axis: .vertical)
                        .textFieldStyle(.plain).lineLimit(1...5)
                        .padding(.horizontal, 16).padding(.vertical, 11)
                        .background(Color.black.opacity(0.42), in: .rect(cornerRadius: 18))
                        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Color.white.opacity(0.34)) }
                    Button("Write the fix card") { model.complain(deliverable.id, problem) }.buttonStyle(.glass).controlSize(.large).disabled(problem.isEmpty)
                }
                Text("Nothing is posted on Trello. A helper writes the card, and you paste it there.").font(.system(size: 13)).foregroundStyle(Color.soft)
            }
        }
    }
}

/// At the top of Overview until the user answered.
struct ReadyToTry: View {
    let deliverable: Deliverable
    @Environment(AppModel.self) private var model

    var body: some View {
        let plan = model.testPlan(deliverable)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("Ready to try").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.cherryLight)
                Text(deliverable.project).font(.system(size: 13, weight: .semibold))
                TopicTag(project: deliverable.project, topic: deliverable.feature)
                Spacer()
                Button("See everything") { model.pickedDeliverable = deliverable.id; model.screen = .deliverables }.buttonStyle(.glass)
            }
            Text(deliverable.name).font(.system(size: 28, weight: .semibold)).tracking(-0.4).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if !deliverable.promise.isEmpty { Text(deliverable.promise).font(.system(size: 16)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true) }
            // Step 12: while he tests, results are given one by one on the deliverable, never approved from here.
            if plan.phase == .testing {
                HStack(spacing: 14) {
                    Text(plan.items.isEmpty ? "Scenarios to test \(testPlace(plan)) are on their way"
                         : plan.items.count == 1 ? "1 thing to test \(testPlace(plan))" : "\(plan.items.count) things to test \(testPlace(plan))")
                        .font(.system(size: 16, weight: .medium))
                    Button { model.pickedDeliverable = deliverable.id; model.screen = .deliverables } label: {
                        Text("Test it").font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 5)
                    }
                    .buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(Color.cherry).controlSize(.large)
                }
            } else {
                HowToTry(deliverable: deliverable)
                Verdict(deliverable: deliverable)
            }
        }
        .padding(26)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pane(24, tint: Color.cherry.opacity(0.22))
    }
}

private struct DeliverableForm: View {
    let original: Deliverable
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var d: Deliverable
    @State private var suggesting = false
    @State private var problem: String?

    init(original: Deliverable) { self.original = original; _d = State(initialValue: original) }

    private var isNew: Bool { !model.book.deliverables.contains { $0.id == original.id } }
    private var cards: [FeatureCard] { model.boardCards.of(project: d.project, feature: d.feature) }
    private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section(isNew ? "New deliverable" : "Edit deliverable") {
                    Picker("Project", selection: $d.project) {
                        if !model.snapshot.projects.contains(d.project) { Text(d.project.isEmpty ? "Choose" : d.project).tag(d.project) }
                        ForEach(model.snapshot.projects, id: \.self) { Text($0).tag($0) }
                    }
                    HStack {
                        TextField("Feature", text: $d.feature, prompt: Text("PI-33"))
                        Menu("Choose") { ForEach(model.boardCards.features(project: d.project), id: \.self) { f in Button(f) { d.feature = f } } }.fixedSize()
                    }
                    HStack {
                        Text(trimmed(d.feature).isEmpty ? "All cards with this feature belong to it." : cards.count == 1 ? "1 card has this feature." : "\(cards.count) cards have this feature.").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        if suggesting { ProgressView().controlSize(.small) }
                        Button(suggesting ? "Reading the cards" : "Suggest the text") { suggest() }.disabled(suggesting || cards.isEmpty)
                    }
                }
                Section("What you get") {
                    TextField("Name", text: field(\.name, "name"), prompt: Text("Pay with a gift card"))
                    TextField("What you will be able to do", text: field(\.promise, "promise"), axis: .vertical).lineLimit(1...3)
                }
                Section("How to try it, if you know it already") {
                    TextField("Link", text: field(\.link, "link"), prompt: Text("https://"))
                    TextField("Steps", text: field(\.steps, "steps"), axis: .vertical).lineLimit(2...8)
                    Text("What is missing is completed by a helper when all cards are done.").font(.callout).foregroundStyle(.secondary)
                }
                Section("Production rollout") {
                    Picker("Rollout card", selection: Binding(get: { d.rollout }, set: { d.rollout = $0; d.suggested.remove("rollout") })) {
                        Text("Not chosen yet").tag(String?.none)
                        ForEach(cards) { Text($0.seen.title).lineLimit(1).tag(String?.some($0.id)) }
                        if let r = d.rollout, !cards.contains(where: { $0.id == r }) { Text(d.cards[r]?.title ?? "A card without this feature").tag(String?.some(r)) }
                    }
                    Text("The card that brings the feature to production. Without it, the deliverable can never be ready.").font(.callout).foregroundStyle(.secondary)
                }
                if !d.suggested.isEmpty { Text("Suggested by a helper: \(d.suggested.sorted().joined(separator: ", ")). Read it before you save.").foregroundStyle(Color.amber) }
                if let problem { Text(problem).foregroundStyle(Color.amber) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(trimmed(d.name).isEmpty || trimmed(d.feature).isEmpty || d.project.isEmpty || suggesting)
            }
            .controlSize(.large)
            .padding(16)
        }
        .frame(width: 620, height: 680)
    }

    /// What the user types is no longer a suggestion.
    private func field(_ path: WritableKeyPath<Deliverable, String>, _ name: String) -> Binding<String> {
        Binding(get: { d[keyPath: path] }, set: { if $0 != d[keyPath: path] { d[keyPath: path] = $0; d.suggested.remove(name) } })
    }

    private func suggest() {
        let project = d.project, feature = d.feature
        suggesting = true
        problem = nil
        Task {
            do {
                let found = try await model.suggestDeliverable(project: project, feature: feature)
                if d.project == project, d.feature == feature { d.complete(found) }
            } catch { problem = "\(error)" }
            suggesting = false
        }
    }

    private func save() {
        d.name = trimmed(d.name); d.feature = trimmed(d.feature); d.promise = trimmed(d.promise); d.link = trimmed(d.link); d.steps = trimmed(d.steps)
        if !d.link.isEmpty, d.url == nil { problem = "The link has to be a full address that starts with https://"; return }
        // He read the name, the promise and the rollout here. The link and the steps are confirmed when he tries it.
        d.suggested.formIntersection(["link", "steps"])
        if model.save(d) { dismiss() } else { problem = model.canEditDeliverables ? "\(d.feature) already has a deliverable." : "The board can't be read right now. Try again in a minute." }
    }
}

/// Changes the feature of a card in Cherry Flow only.
struct FeatureMenu: View {
    let task: TaskItem
    @Environment(AppModel.self) private var model
    @State private var asking = false
    @State private var other = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("Feature").font(.system(size: 14, weight: .semibold))
                Menu(task.topic ?? "None") {
                    ForEach(model.boardCards.features(project: task.project), id: \.self) { f in Button(f) { model.setFeature(f, of: task.id) } }
                    Divider()
                    Button("Another one") { other = ""; asking = true }
                    Button("None") { model.setFeature("", of: task.id) }
                    if model.hasOwnFeature(task.id) { Button("Use the one from Trello") { model.setFeature(nil, of: task.id) } }
                }
                .fixedSize()
                .disabled(!model.canEditDeliverables)
            }
            if model.hasOwnFeature(task.id) { Text("Set by you. Trello is not changed.").font(.system(size: 13)).foregroundStyle(Color.soft) }
        }
        .alert("Feature of this card", isPresented: $asking) {
            TextField("PI-33", text: $other)
            Button("Save") { let name = other.trimmingCharacters(in: .whitespacesAndNewlines); if !name.isEmpty { model.setFeature(name, of: task.id) } }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// Step 8: the feature's stages, in order, with what each ran and what was decided.
private struct StageRows: View {
    let deliverable: Deliverable
    /// The stage agent's raw note, shown when no test panel reads it for him.
    var showNote = true
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Stages").font(.system(size: 14, weight: .semibold)).padding(.bottom, 4)
            ForEach(Array(deliverable.stages.enumerated()), id: \.offset) { _, s in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(title(s)).frame(width: 150, alignment: .leading)
                    Text(state(s)).foregroundStyle(color(s)).frame(width: 150, alignment: .leading)
                    Text(s.pins.isEmpty ? (s.reason ?? "") : s.pins.joined(separator: "  ")).font(.system(size: 12)).foregroundStyle(Color.soft).lineLimit(2).textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 12).frame(minHeight: 32)
                .background(Color.white.opacity(deliverable.awaiting?.kind == s.kind ? 0.10 : 0.04), in: .rect(cornerRadius: 10))
            }
            if showNote, let note = model.stageEvidence(deliverable), !note.isEmpty {
                Text(note).font(.system(size: 12)).foregroundStyle(Color.soft).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
        }
    }

    private func title(_ s: Stage) -> String {
        let name = s.kind == .local ? "Local" : "\(s.kind == .dev ? "Dev" : "Prod") (\(s.environment ?? s.kind.rawValue))"
        return s.round > 1 ? "\(name), round \(s.round)" : name
    }
    private func state(_ s: Stage) -> String {
        switch s.decided {
        case .approved: "Approved" + (s.at.map { " " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "")
        case .rejected: "Rejected"
        case .void: "Void"
        case .skipped: "Skipped"
        case nil:
            if deliverable.approvedOnCard(s) { "Approved on its card" }
            else if let stuck = deliverable.stuck, stuck.stage.kind == s.kind { stuck.trouble == .question ? "Has a question for you" : stuck.trouble == .pinsDiffer ? "Would ship other code" : "Stopped" }
            else if deliverable.awaiting?.kind == s.kind { "Waiting for you" }
            else { s.card == nil ? "Not planned" : "Not ready yet" }
        }
    }
    private func color(_ s: Stage) -> Color {
        switch s.decided {
        case .approved: Color.live
        case .rejected: Color.amber
        default:
            if deliverable.approvedOnCard(s) { Color.live }
            else if deliverable.stuck?.stage.kind == s.kind { Color.amber }
            else { deliverable.awaiting?.kind == s.kind ? Color.cherryLight : Color.soft }
        }
    }
}

// MARK: Step 13

/// After it shipped: how to open it, from the note of the last stage first; earlier stages folded underneath.
private struct HowToOpen: View {
    let notes: [OpenNote]
    @State private var earlier = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("How to open it").font(.system(size: 14, weight: .semibold))
            if let first = notes.first { StageOpen(open: first) }
            if notes.count > 1 {
                DisclosureGroup(isExpanded: $earlier) {
                    VStack(alignment: .leading, spacing: 14) { ForEach(Array(notes.dropFirst().enumerated()), id: \.offset) { _, n in StageOpen(open: n) } }.padding(.top, 8)
                } label: { Text("Earlier stages").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.soft) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 16))
    }
}

/// One stage's link, needs, steps (commands with Copy) and pins.
private struct StageOpen: View {
    let open: OpenNote

    var body: some View {
        let s = open.stage, n = open.note
        VStack(alignment: .leading, spacing: 8) {
            Text(s.kind == .local ? "Local" : s.environment ?? s.kind.rawValue.capitalized).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.cherryLight)
            if let link = n.link { Text(link).font(.system(size: 14)).textSelection(.enabled).lineLimit(2) }
            ForEach(n.needs, id: \.self) { Text("Needs: \($0)").font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            if !n.steps.isEmpty { StepList(steps: n.steps) }
            Text(open.pinsLine).font(.system(size: 12)).foregroundStyle(Color.soft).textSelection(.enabled)
        }
    }
}

/// Prod would ship other commits than he approved: what each side holds, and his two choices.
private struct PinsChoice: View {
    let deliverable: Deliverable
    @Environment(AppModel.self) private var model
    @State private var anyway = false
    @State private var reason = ""

    var body: some View {
        let p = model.pinsDiffer(deliverable)
        VStack(alignment: .leading, spacing: 12) {
            Text("Prod would ship code you didn't approve").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.amber)
            if let p {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow { Text("Approved").foregroundStyle(Color.soft); Text(p.approved.isEmpty ? "none" : shortPins(p.approved)).textSelection(.enabled) }
                    GridRow { Text("Would ship").foregroundStyle(Color.soft); Text(p.would.isEmpty ? "not reported" : shortPins(p.would)).textSelection(.enabled) }
                }
                .font(.system(size: 14))
                ForEach(Array(compareLinks(p).enumerated()), id: \.offset) { _, link in
                    Button("See the commits between them in \(link.repo)") { model.open(link.url) }.buttonStyle(.link)
                }
                Text(p.blocked ? "Nothing was deployed." : "The stage note already pins these commits: check what is running before you choose.")
                    .font(.system(size: 13)).foregroundStyle(Color.soft)
            } else {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Reading the card").font(.system(size: 13)).foregroundStyle(Color.soft) }
            }
            HStack(spacing: 10) {
                Button("Test it again from local") { model.testAgain(deliverable.id) }.buttonStyle(.borderedProminent).tint(Color.cherry)
                if !anyway { Button("Ship it anyway…") { anyway = true }.buttonStyle(.bordered).disabled(p?.would.isEmpty ?? true) }
            }
            .controlSize(.large)
            if anyway {
                HStack(alignment: .top, spacing: 8) {
                    TextField("Why is it fine to ship these commits?", text: $reason, axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...3)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 10))
                        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.25)) }
                    Button("Ship it anyway") { model.shipAnyway(deliverable.id, reason: reason) }
                        .buttonStyle(.borderedProminent).tint(Color.cherry).disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel") { anyway = false }.buttonStyle(.bordered)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.amber.opacity(0.10), in: .rect(cornerRadius: 16))
    }
}

/// On a decision or a card panel: a stage waiting for him is tested and approved on its deliverable, never by typing here.
struct StageHandoff: View {
    let deliverable: Deliverable
    @Environment(AppModel.self) private var model

    var body: some View {
        let pins = deliverable.stuck?.trouble == .pinsDiffer
        VStack(alignment: .leading, spacing: 10) {
            Text(pins ? "Prod would ship code you didn't approve. Choose on the deliverable: test it again from local, or ship it anyway with a reason."
                      : "This stage is tested and approved on its deliverable, where the steps are. The approval there records which commits you approved.")
                .font(.system(size: 14)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            Button { model.openDeliverable(deliverable.id) } label: {
                Text(pins ? "Choose on \(deliverable.name)" : "Test and approve").font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 5)
            }
            .buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(Color.cherry).controlSize(.large)
        }
    }
}

// MARK: Step 13b

/// Why it is stuck and the way out: his merge, or the chain with a helper's suggestion and a snooze.
private struct StuckPanel: View {
    let deliverable: Deliverable
    let stall: Stall
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch stall {
            case .needsMerge(let card, let pr):
                Text("Needs your merge").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.amber)
                Text("\(card) waits for PR #\(pr.lastPathComponent) to be merged, and only you merge it. The dispatcher continues by itself within 30 minutes of the merge.")
                    .font(.system(size: 14)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                if model.mergeAsk(card) != nil { MergeAsk(card: card, pr: pr) } else {
                    Button { model.open(pr) } label: { Text("Open PR #\(pr.lastPathComponent)").font(.system(size: 15, weight: .semibold)).padding(.horizontal, 10).padding(.vertical, 4) }
                        .buttonStyle(.borderedProminent).tint(Color.cherry).controlSize(.large)
                }
            case .quiet(let since, let chain, let card):
                Text(stuckFor(since, now: Date())).font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.amber)
                Text("Nothing on this feature changed since \(since.formatted(date: .omitted, time: .shortened)). What waits on what:").font(.system(size: 13)).foregroundStyle(Color.soft)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(chain, id: \.self) { Text("• " + $0).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                }
                if let s = deliverable.unstick { Suggestion(deliverable: deliverable, suggestion: s) }
                else if model.starting.contains(deliverable.id) || deliverable.job?.kind == .unstick {
                    HStack(spacing: 10) { ProgressView().controlSize(.small); Text("A helper is looking for what would get it moving").font(.system(size: 13)).foregroundStyle(Color.soft) }
                } else if let problem = model.jobProblems[deliverable.id] {
                    Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber)
                }
                HStack(spacing: 10) {
                    Button("Open \(card)") { model.openTask = card }.buttonStyle(.bordered)
                    Button("Ask a helper what to do") { model.askUnstick(deliverable.id) }.buttonStyle(.borderedProminent).tint(Color.cherry)
                        .disabled(model.starting.contains(deliverable.id) || deliverable.job != nil)
                    Button("Snooze for a day") { model.snoozeStuck(deliverable.id) }.buttonStyle(.bordered)
                }
                .controlSize(.large)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.amber.opacity(0.10), in: .rect(cornerRadius: 16))
    }
}

/// The helper's suggestion, and the one thing the app can do for him once he confirms.
private struct Suggestion: View {
    let deliverable: Deliverable
    let suggestion: UnstickSuggestion
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("The helper suggests").font(.system(size: 13, weight: .semibold))
            Text(suggestion.text).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            switch suggestion.action {
            case .createCard(let text)?:
                ScrollView { Text(text).font(.system(size: 12)).foregroundStyle(Color.soft).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 180)
                Button("Create this card in To Do") { model.doUnstick(deliverable.id) }.buttonStyle(.borderedProminent).tint(Color.cherry)
            case .mergePR(let url)?:
                Button("Open PR #\(url.lastPathComponent) to merge it") { model.doUnstick(deliverable.id) }.buttonStyle(.borderedProminent).tint(Color.cherry)
            case .moveToReady(let card)?:
                Button("Move \(card) to Ready") { model.doUnstick(deliverable.id) }.buttonStyle(.borderedProminent).tint(Color.cherry)
            case nil:
                EmptyView()
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 12))
    }
}
