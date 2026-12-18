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
                Text("Deliverables", tableName: "Deliverables", bundle: .cherry).font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { form = Deliverable(project: model.project ?? model.snapshot.projects.first ?? "", feature: "", name: "") } label: { Text("New deliverable…", tableName: "Deliverables", bundle: .cherry) }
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
                                    Text("Shipped (\(shipped.count))", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.soft)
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
                    Text("No deliverables yet", tableName: "Deliverables", bundle: .cherry).font(.system(size: 28, weight: .semibold))
                    Text("A deliverable is a finished feature you can open and use. Describe it now, and Cherry Flow shows it to you when all its tasks are done.", tableName: "Deliverables", bundle: .cherry)
                        .foregroundStyle(Color.soft).multilineTextAlignment(.center).frame(maxWidth: 460)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.leading, 20).padding(.trailing, 30).padding(.vertical, 26)
        .sheet(item: $form) { DeliverableForm(original: $0).environment(model).preferredColorScheme(.dark) }
        .onAppear { DeliverableProbe.start(model: model) { form = $0 } } // only with --deliverable-probe (CF-343)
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
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(testing ?? deliverable.shownStageLine ?? status.shown).fontWeight(.medium).foregroundStyle(status == .ready ? Color.cherryLight : status == .waitingForYou ? Color.amber : Color.white)
                Spacer(minLength: 6)
                (p.all == 0 ? Text("no cards", tableName: "Deliverables", bundle: .cherry) : p.needYou > 0 ? Text("\(p.done) of \(p.all) done, \(p.needYou) need you", tableName: "Deliverables", bundle: .cherry) : Text("\(p.done) of \(p.all) done", tableName: "Deliverables", bundle: .cherry)).foregroundStyle(Color.soft)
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
        return String(localized: "Test \(testPlace(plan)): \(checkedCount(deliverable.testRun, plan)) of \(plan.items.count)", table: "Deliverables", bundle: .cherry)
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
                        TopicTag(project: d.project, topic: d.feature, focusTip: true).contextMenu { GroupEditMenu(project: d.project, feature: d.feature) }
                        Spacer()
                        Button(action: edit) { Text("Edit", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass).disabled(!model.canEditDeliverables)
                        Button { removing = true } label: { Text("Delete", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass)
                    }
                    Text(d.name).font(.system(size: 28, weight: .semibold)).tracking(-0.4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if !d.promise.isEmpty { Text(d.promise).font(.system(size: 16)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                    TestPanel(deliverable: d, plan: plan) { id in withAnimation(Motion.a(Motion.move, still)) { proxy.scrollTo(TestPanel.rowID(id), anchor: .top) } }
                    StatusLine(deliverable: d, plan: plan).frame(maxWidth: 420)
                    if d.stuck?.trouble == .pinsDiffer { PinsChoice(deliverable: d) }
                    if !d.stages.isEmpty { StageRows(deliverable: d, showNote: !panel && model.singlePRRolloutChoice(d) == nil) }
                    if let on = d.singlePR { SinglePRMode(on: on, links: d.singlePRs) }
                    if let merged = model.singlePRMerged(d) { SinglePRMergedBox(merged: merged) }
                    // CF-414: the release of each repo the delivery merged, with or without a single PR.
                    let releases = model.deliveryReleases(d)
                    if !releases.isEmpty { DeliveryReleasesBox(rows: releases) }
                    // CF-277: gh failed on the single PR. Shown here whatever the panel or the complaint shows.
                    if let problem = model.singlePRProblem(d.id) { Text(verbatim: problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
                    if let line = model.estimateLine(d) { Text(line).font(.system(size: 13)).foregroundStyle(Color.soft) }
                    ForEach(d.hints(locale: .current, settings: model.projectBook.projects[d.project]), id: \.self) { Text($0).font(.system(size: 14, weight: .medium)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
                    if let c = d.complaint { ComplaintView(deliverable: d, complaint: c) }
                    // Step 12c: once there are scenarios, the panel or its preview says how to try it; the free text goes.
                    if !panel && plan.items.isEmpty {
                        HowToTry(deliverable: d)
                        if d.status == .ready { Verdict(deliverable: d) }
                    }
                    if d.status == .accepted {
                        HStack(spacing: 12) {
                            let date = d.acceptedAt.map { $0.formatted(date: .abbreviated, time: .omitted) }
                            let summary = d.stages.isEmpty ? nil : acceptedText(d, settings: model.projectBook.projects[d.project])
                            Group {
                                if let date, let summary { Text("Shipped on \(date): \(summary)", tableName: "Deliverables", bundle: .cherry) }
                                else if let date { Text("Shipped on \(date)", tableName: "Deliverables", bundle: .cherry) }
                                else if let summary { Text("Shipped: \(summary)", tableName: "Deliverables", bundle: .cherry) }
                                else { Text("Shipped", tableName: "Deliverables", bundle: .cherry) }
                            }.foregroundStyle(Color.soft)
                            Button { model.reopen(d.id) } label: { Text("Reopen", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass)
                        }
                        if !d.howToOpen.isEmpty { HowToOpen(notes: d.howToOpen, settings: model.projectBook.projects[d.project]) }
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
        .confirmationDialog(Text("Delete \(d.name)?", tableName: "Deliverables", bundle: .cherry), isPresented: $removing) {
            Button(role: .destructive) { model.removeDeliverable(d.id) } label: { Text("Delete", tableName: "Deliverables", bundle: .cherry) }
        } message: { Text("Its text and your answers are gone. The cards stay as they are.", tableName: "Deliverables", bundle: .cherry) }
    }

    private var cards: some View {
        let order: [CardStage] = [.needsYou, .moving, .resting, .done, .dropped]
        let sorted = d.cards.sorted { a, b in (order.firstIndex(of: a.value.stage) ?? 0, a.value.title) < (order.firstIndex(of: b.value.stage) ?? 0, b.value.title) }
        return VStack(alignment: .leading, spacing: 4) {
            Text("Cards", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold)).padding(.bottom, 4)
            ForEach(sorted, id: \.key) { id, c in
                Button { if model.task(id) != nil { model.openTask = id } else { model.open(URL(string: "https://trello.com/c/\(c.shortLink)")!) } } label: {
                    HStack(spacing: 10) {
                        Text(c.title).lineLimit(1).foregroundStyle(c.stage == .dropped ? Color.soft : Color.white)
                        if id == d.rollout { Text("Rollout", tableName: "Deliverables", bundle: .cherry).font(.system(size: 12, weight: .semibold)).padding(.horizontal, 7).padding(.vertical, 2).background(Color.white.opacity(0.16), in: .capsule) }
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
        case .done: String(localized: "Done", table: "Deliverables", bundle: .cherry)
        case .dropped: String(localized: "Does not count", table: "Deliverables", bundle: .cherry)
        case .needsYou: String(localized: "Needs you", table: "Deliverables", bundle: .cherry)
        case .moving: c.started ? String(localized: "Being worked on", table: "Deliverables", bundle: .cherry) : String(localized: "Can start", table: "Deliverables", bundle: .cherry)
        case .resting: c.started ? String(localized: "Not moving", table: "Deliverables", bundle: .cherry) : String(localized: "Not started", table: "Deliverables", bundle: .cherry)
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
                Text("How to try it", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold))
                if !d.steps.isEmpty { Text(d.steps).font(.system(size: 15)).lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                if let url = d.url { Text(url.absoluteString).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled).lineLimit(2) }
                if suggested {
                    HStack(spacing: 10) {
                        Text("Suggested by a helper. Check the address before you open it.", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.amber)
                        Button { model.confirmSuggestions(d.id) } label: { Text("It is right", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass)
                    }
                }
                if d.status == .ready {
                    if model.starting.contains(d.id) || d.job?.kind == .finish { Waiting(text: String(localized: "A helper is looking for the link and the steps", table: "Deliverables", bundle: .cherry)) }
                    else if d.url == nil || d.steps.isEmpty { Button { model.askToFinish(d.id) } label: { Text("Ask a helper for what is missing", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass) }
                }
                if d.complaint == nil, let problem = model.helperProblem(d.id) { Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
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
            Text("What you found", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            Text(complaint.text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if let fix = complaint.fix {
                Text("Fix card", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold)).padding(.top, 4)
                ScrollView { Text(fix).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 220)
                HStack(spacing: 10) {
                    Button { model.copy(fix) } label: { Text("Copy the card", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass).controlSize(.large)
                    (deliverable.stages.isEmpty || !model.onCherry ? Text("Create it on Trello with the feature \(deliverable.feature). It joins by itself.", tableName: "Deliverables", bundle: .cherry) : Text("Cherry Flow put it in To Do. When it is done, the stages start again from the first one.", tableName: "Deliverables", bundle: .cherry)).font(.system(size: 13)).foregroundStyle(Color.soft)
                }
            } else if model.starting.contains(deliverable.id) || deliverable.job?.kind == .fix {
                Waiting(text: String(localized: "A helper is looking for the cause and writes the fix card", table: "Deliverables", bundle: .cherry))
            } else {
                if let problem = model.helperProblem(deliverable.id) { Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
                Button { model.askForFix(deliverable.id) } label: { Text("Ask a helper to write the fix card", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass)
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
                    Button { model.open(url) } label: { Text("Open it", tableName: "Deliverables", bundle: .cherry).font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 5) }
                        .buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(Color.cherry)
                }
                Button { model.accept(deliverable.id) } label: { deliverable.awaiting.map { Text("Approve \($0.kind.rawValue)", tableName: "Deliverables", bundle: .cherry) } ?? Text("It's good", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass)
                Button { writing = true } label: { Text("Something's wrong", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass)
            }
            .controlSize(.large)
            if writing {
                HStack(spacing: 8) {
                    TextField(text: $text, axis: .vertical) { Text("What did you see, and what did you expect?", tableName: "Deliverables", bundle: .cherry) }
                        .textFieldStyle(.plain).lineLimit(1...5)
                        .padding(.horizontal, 16).padding(.vertical, 11)
                        .background(Color.black.opacity(0.42), in: .rect(cornerRadius: 18))
                        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Color.white.opacity(0.34)) }
                    Button { model.complain(deliverable.id, problem) } label: { Text("Write the fix card", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass).controlSize(.large).disabled(problem.isEmpty)
                }
                Text("Nothing is posted on Trello. A helper writes the card, and you paste it there.", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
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
                Text("Ready to try", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.cherryLight)
                Text(deliverable.project).font(.system(size: 13, weight: .semibold))
                TopicTag(project: deliverable.project, topic: deliverable.feature, focusTip: true)
                Spacer()
                Button { model.pickedDeliverable = deliverable.id; model.screen = .deliverables } label: { Text("See everything", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.glass)
            }
            Text(deliverable.name).font(.system(size: 28, weight: .semibold)).tracking(-0.4).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if !deliverable.promise.isEmpty { Text(deliverable.promise).font(.system(size: 16)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true) }
            // Step 12: while he tests, results are given one by one on the deliverable, never approved from here.
            if plan.phase == .testing {
                HStack(spacing: 14) {
                    let place = testPlace(plan)
                    (plan.items.isEmpty ? Text("Scenarios to test \(place) are on their way", tableName: "Deliverables", bundle: .cherry)
                     : plan.items.count == 1 ? Text("1 thing to test \(place)", tableName: "Deliverables", bundle: .cherry)
                     : Text("\(plan.items.count) things to test \(place)", tableName: "Deliverables", bundle: .cherry))
                        .font(.system(size: 16, weight: .medium))
                    Button { model.pickedDeliverable = deliverable.id; model.screen = .deliverables } label: {
                        Text("Test it", tableName: "Deliverables", bundle: .cherry).font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 5)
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
                Section(isNew ? String(localized: "New deliverable", table: "Deliverables", bundle: .cherry) : String(localized: "Edit deliverable", table: "Deliverables", bundle: .cherry)) {
                    Picker(selection: $d.project) {
                        if !model.snapshot.projects.contains(d.project) { (d.project.isEmpty ? Text("Choose", tableName: "Deliverables", bundle: .cherry) : Text(verbatim: d.project)).tag(d.project) }
                        ForEach(model.snapshot.projects, id: \.self) { Text($0).tag($0) }
                    } label: { Text("Project", tableName: "Deliverables", bundle: .cherry) }
                    HStack {
                        TextField(text: $d.feature, prompt: Text(verbatim: "PI-33")) { Text("Feature", tableName: "Deliverables", bundle: .cherry) }
                        Menu { ForEach(model.boardCards.features(project: d.project), id: \.self) { f in Button(f) { d.feature = f } } } label: { Text("Choose", tableName: "Deliverables", bundle: .cherry) }.fixedSize()
                    }
                    HStack {
                        (trimmed(d.feature).isEmpty ? Text("All cards with this feature belong to it.", tableName: "Deliverables", bundle: .cherry) : Text("\(cards.count) cards have this feature.", tableName: "Deliverables", bundle: .cherry)).font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        if suggesting { ProgressView().controlSize(.small) }
                        Button { suggest() } label: { suggesting ? Text("Reading the cards", tableName: "Deliverables", bundle: .cherry) : Text("Suggest the text", tableName: "Deliverables", bundle: .cherry) }.disabled(suggesting || cards.isEmpty)
                    }
                }
                Section(String(localized: "What you get", table: "Deliverables", bundle: .cherry)) {
                    TextField(text: field(\.name, "name", oneLine: " "), prompt: Text("Pay with a gift card", tableName: "Deliverables", bundle: .cherry), axis: .vertical) { Text("Name", tableName: "Deliverables", bundle: .cherry) }.lineLimit(1...4)
                    TextField(text: field(\.promise, "promise"), axis: .vertical) { Text("What you will be able to do", tableName: "Deliverables", bundle: .cherry) }.lineLimit(1...3)
                }
                Section(String(localized: "How to try it, if you know it already", table: "Deliverables", bundle: .cherry)) {
                    TextField(text: field(\.link, "link", oneLine: ""), prompt: Text(verbatim: "https://"), axis: .vertical) { Text("Link", tableName: "Deliverables", bundle: .cherry) }.lineLimit(1...4)
                    TextField(text: field(\.steps, "steps"), axis: .vertical) { Text("Steps", tableName: "Deliverables", bundle: .cherry) }.lineLimit(2...8)
                    Text("What is missing is completed by a helper when all cards are done.", tableName: "Deliverables", bundle: .cherry).font(.callout).foregroundStyle(.secondary)
                }
                Section(String(localized: "Production rollout", table: "Deliverables", bundle: .cherry)) {
                    Picker(selection: Binding(get: { d.rollout }, set: { d.rollout = $0; d.suggested.remove("rollout") })) {
                        Text("Not chosen yet", tableName: "Deliverables", bundle: .cherry).tag(String?.none)
                        ForEach(cards) { Text($0.seen.title).lineLimit(1).tag(String?.some($0.id)) }
                        if let r = d.rollout, !cards.contains(where: { $0.id == r }) { Text(d.cards[r]?.title ?? String(localized: "A card without this feature", table: "Deliverables", bundle: .cherry)).tag(String?.some(r)) }
                    } label: { Text("Rollout card", tableName: "Deliverables", bundle: .cherry) }
                    Text("The card that brings the feature to production. Without it, the deliverable can never be ready.", tableName: "Deliverables", bundle: .cherry).font(.callout).foregroundStyle(.secondary)
                }
                if !d.suggested.isEmpty { Text("Suggested by a helper: \(d.suggested.sorted().map(fieldName).joined(separator: ", ")). Read it before you save.", tableName: "Deliverables", bundle: .cherry).foregroundStyle(Color.amber) }
                if let problem { Text(problem).foregroundStyle(Color.amber) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button { dismiss() } label: { Text("Cancel", tableName: "Common", bundle: .cherry) }.keyboardShortcut(.cancelAction)
                Button { save() } label: { Text("Save", tableName: "Common", bundle: .cherry) }.keyboardShortcut(.defaultAction).disabled(trimmed(d.name).isEmpty || trimmed(d.feature).isEmpty || d.project.isEmpty || suggesting)
            }
            .controlSize(.large)
            .padding(16)
        }
        .frame(width: 620, height: 680)
        .dismissOnOutsideClick(
            id: "deliverable-form-sheet",
            kind: .sheet,
            zOrder: PanelLayer.sheet
        ) {
            dismiss()
        }
    }

    /// A field's name in "Suggested by a helper: …". The stored names stay English.
    private func fieldName(_ name: String) -> String {
        switch name {
        case "name": String(localized: "name", table: "Deliverables", bundle: .cherry)
        case "promise": String(localized: "promise", table: "Deliverables", bundle: .cherry)
        case "link": String(localized: "link", table: "Deliverables", bundle: .cherry)
        case "steps": String(localized: "steps", table: "Deliverables", bundle: .cherry)
        case "rollout": String(localized: "rollout", table: "Deliverables", bundle: .cherry)
        default: name
        }
    }

    /// What the user types is no longer a suggestion. A one-line field (`oneLine`: what a line break becomes) wraps on
    /// screen (CF-343) but drops any line break typed or pasted into it, so the saved value stays one line.
    private func field(_ path: WritableKeyPath<Deliverable, String>, _ name: String, oneLine joiner: String? = nil) -> Binding<String> {
        Binding(get: { d[keyPath: path] }, set: { new in
            let value = joiner.map { oneLineField(new, joiner: $0) } ?? new
            if value != d[keyPath: path] { d[keyPath: path] = value; d.suggested.remove(name) }
        })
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
        d.name = trimmed(oneLineField(d.name)); d.feature = trimmed(d.feature); d.promise = trimmed(d.promise); d.link = oneLineLink(d.link); d.steps = trimmed(d.steps)
        if !d.link.isEmpty, d.url == nil { problem = String(localized: "The link has to be a full address that starts with https://", table: "Deliverables", bundle: .cherry); return }
        // He read the name, the promise and the rollout here. The link and the steps are confirmed when he tries it.
        d.suggested.formIntersection(["link", "steps"])
        if model.save(d) { dismiss() } else { problem = model.canEditDeliverables ? String(localized: "\(d.feature) already has a deliverable.", table: "Deliverables", bundle: .cherry) : String(localized: "The board can't be read right now. Try again in a minute.", table: "Deliverables", bundle: .cherry) }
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
            // CF-313: label and menu side by side as before when they fit; else the menu goes under the label, and a
            // name too long even for that wraps onto more lines inside the menu's button. Never wider than the panel,
            // and the whole name always shows.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { label; menu.fixedSize() }
                VStack(alignment: .leading, spacing: 6) { label; menu.fixedSize() }
                VStack(alignment: .leading, spacing: 6) { label; wrappingMenu }
            }
            if model.hasOwnFeature(task.id) { Text("Set by you. Trello is not changed.", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft) }
        }
        .alert(Text("Feature of this card", tableName: "Deliverables", bundle: .cherry), isPresented: $asking) {
            TextField(text: $other) { Text(verbatim: "PI-33") }
            Button { let name = other.trimmingCharacters(in: .whitespacesAndNewlines); if !name.isEmpty { model.setFeature(name, of: task.id) } } label: { Text("Save", tableName: "Common", bundle: .cherry) }
            Button(role: .cancel) {} label: { Text("Cancel", tableName: "Common", bundle: .cherry) }
        }
    }

    private var label: some View { Text("Feature", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold)) }

    private var current: Text { task.topic.map { Text(verbatim: $0) } ?? Text("None", tableName: "Deliverables", bundle: .cherry) }

    @ViewBuilder private var items: some View {
        ForEach(model.boardCards.features(project: task.project), id: \.self) { f in Button(f) { model.setFeature(f, of: task.id) } }
        Divider()
        Button { other = ""; asking = true } label: { Text("Another one", tableName: "Deliverables", bundle: .cherry) }
        Button { model.setFeature("", of: task.id) } label: { Text("None", tableName: "Deliverables", bundle: .cherry) }
        if model.hasOwnFeature(task.id) { Button { model.setFeature(nil, of: task.id) } label: { Text("Use the one from Trello", tableName: "Deliverables", bundle: .cherry) } }
    }

    private var menu: some View {
        Menu { items } label: { current }
            .disabled(!model.canEditDeliverables)
    }

    /// The same menu for a name wider than the panel: its button is drawn here so the name can wrap.
    private var wrappingMenu: some View {
        Menu { items } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                current.font(.system(size: 13)).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold)).accessibilityHidden(true)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.12), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .disabled(!model.canEditDeliverables)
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
            Text("Stages", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold)).padding(.bottom, 4)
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
        let env = s.kind == .prod && s.usesDefaultEnvironment(settings: model.projectBook.projects[deliverable.project]) && s.environment == "production" ? String(localized: "production", table: "Deliverables", bundle: .cherry) : s.environment ?? s.kind.rawValue
        let name = s.kind == .local ? String(localized: "Local", table: "Deliverables", bundle: .cherry) : s.kind == .dev ? String(localized: "Dev (\(env))", table: "Deliverables", bundle: .cherry) : String(localized: "Prod (\(env))", table: "Deliverables", bundle: .cherry)
        return s.round > 1 ? String(localized: "\(name), round \(s.round)", table: "Deliverables", bundle: .cherry) : name
    }
    private func state(_ s: Stage) -> String {
        switch s.decided {
        case .approved: s.at.map { String(localized: "Approved \($0.formatted(date: .abbreviated, time: .shortened))", table: "Deliverables", bundle: .cherry) } ?? String(localized: "Approved", table: "Deliverables", bundle: .cherry)
        case .rejected: String(localized: "Rejected", table: "Deliverables", bundle: .cherry)
        case .void: String(localized: "Void", table: "Deliverables", bundle: .cherry)
        case .skipped: String(localized: "Skipped", table: "Deliverables", bundle: .cherry)
        case nil:
            if deliverable.approvedOnCard(s) { String(localized: "Approved on its card", table: "Deliverables", bundle: .cherry) }
            else if let stuck = deliverable.stuck, stuck.stage.kind == s.kind {
                stuck.trouble == .question ? String(localized: "Has a question for you", table: "Deliverables", bundle: .cherry)
                : stuck.trouble == .pinsDiffer ? String(localized: "Would ship other code", table: "Deliverables", bundle: .cherry)
                : String(localized: "Stopped", table: "Deliverables", bundle: .cherry)
            }
            else if deliverable.awaiting?.kind == s.kind { String(localized: "Waiting for you", table: "Deliverables", bundle: .cherry) }
            else { s.card == nil ? String(localized: "Not planned", table: "Deliverables", bundle: .cherry) : String(localized: "Not ready yet", table: "Deliverables", bundle: .cherry) }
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
    let settings: ProjectSettings?
    @State private var earlier = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("How to open it", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            if let first = notes.first { StageOpen(open: first, settings: settings) }
            if notes.count > 1 {
                DisclosureGroup(isExpanded: $earlier) {
                    VStack(alignment: .leading, spacing: 14) { ForEach(Array(notes.dropFirst().enumerated()), id: \.offset) { _, n in StageOpen(open: n, settings: settings) } }.padding(.top, 8)
                } label: { Text("Earlier stages", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.soft) }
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
    let settings: ProjectSettings?

    var body: some View {
        let s = open.stage, n = open.note
        VStack(alignment: .leading, spacing: 8) {
            Text(s.kind == .local ? String(localized: "Local", table: "Deliverables", bundle: .cherry) : s.kind == .prod && s.usesDefaultEnvironment(settings: settings) ? String(localized: "Production", table: "Deliverables", bundle: .cherry) : s.environment ?? s.kind.rawValue.capitalized).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.cherryLight)
            if let link = n.link { Text(link).font(.system(size: 14)).textSelection(.enabled).lineLimit(2) }
            ForEach(n.needs, id: \.self) { Text("Needs: \($0)", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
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
            Text("Prod would ship code you didn't approve", tableName: "Deliverables", bundle: .cherry).font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.amber)
            if let p {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow { Text("Approved", tableName: "Deliverables", bundle: .cherry).foregroundStyle(Color.soft); Text(p.approved.isEmpty ? String(localized: "none", table: "Deliverables", bundle: .cherry) : shortPins(p.approved)).textSelection(.enabled) }
                    GridRow { Text("Would ship", tableName: "Deliverables", bundle: .cherry).foregroundStyle(Color.soft); Text(p.would.isEmpty ? String(localized: "not reported", table: "Deliverables", bundle: .cherry) : shortPins(p.would)).textSelection(.enabled) }
                }
                .font(.system(size: 14))
                ForEach(Array(compareLinks(p).enumerated()), id: \.offset) { _, link in
                    Button { model.open(link.url) } label: { Text("See the commits between them in \(link.repo)", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.link)
                }
                (p.blocked ? Text("Nothing was deployed.", tableName: "Deliverables", bundle: .cherry) : Text("The stage note already pins these commits: check what is running before you choose.", tableName: "Deliverables", bundle: .cherry))
                    .font(.system(size: 13)).foregroundStyle(Color.soft)
            } else {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Reading the card", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft) }
            }
            HStack(spacing: 10) {
                Button { model.testAgain(deliverable.id) } label: { Text("Test it again from local", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.borderedProminent).tint(Color.cherry)
                if !anyway { Button { anyway = true } label: { Text("Ship it anyway…", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.bordered).disabled(p?.would.isEmpty ?? true) }
            }
            .controlSize(.large)
            if anyway {
                HStack(alignment: .top, spacing: 8) {
                    TextField(String(localized: "Why is it fine to ship these commits?", table: "Deliverables", bundle: .cherry), text: $reason, axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...3)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 10))
                        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.25)) }
                    Button { model.shipAnyway(deliverable.id, reason: reason) } label: { Text("Ship it anyway", tableName: "Deliverables", bundle: .cherry) }
                        .buttonStyle(.borderedProminent).tint(Color.cherry).disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button { anyway = false } label: { Text("Cancel", tableName: "Common", bundle: .cherry) }.buttonStyle(.bordered)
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
            (pins ? Text("Prod would ship code you didn't approve. Choose on the deliverable: test it again from local, or ship it anyway with a reason.", tableName: "Deliverables", bundle: .cherry)
                  : Text("This stage is tested and approved on its deliverable, where the steps are. The approval there records which commits you approved.", tableName: "Deliverables", bundle: .cherry))
                .font(.system(size: 14)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            Button { model.openDeliverable(deliverable.id) } label: {
                (pins ? Text("Choose on \(deliverable.name)", tableName: "Deliverables", bundle: .cherry) : Text("Test and approve", tableName: "Deliverables", bundle: .cherry)).font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 5)
            }
            .buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(Color.cherry).controlSize(.large)
        }
    }
}

/// CF-276: whether the deliverable runs in single PR mode, and the single PR of each repo once opened (`owner/repo`).
/// Deliverables locked before the mode existed have no value and show nothing.
struct SinglePRMode: View {
    let on: Bool
    let links: [String: URL]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(singlePRModeShown(on)).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.soft)
                .help(singlePRExplanation())
            ForEach(links.keys.sorted(), id: \.self) { repo in
                if let url = links[repo] { Link(destination: url) { Text(verbatim: repo) }.font(.system(size: 13)) }
            }
        }
    }
}


/// CF-279: shown on the deliverable after the single PR is merged and deployed (`Merged:` and `Pinned:` deploy commit).
private struct SinglePRMergedBox: View {
    let merged: SinglePRMergedView

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(merged.merged.enumerated()), id: \.offset) { idx, pr in
                let line = merged.mergedLines[idx]
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: line.label).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.soft)
                    if let url = merged.link(for: pr) {
                        Link(destination: url) { Text(verbatim: line.value) }.font(.system(size: 13, design: .monospaced))
                    } else {
                        Text(verbatim: line.value).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            ForEach(Array(merged.pinnedLines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: line.label).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.soft)
                    Text(verbatim: line.value).font(.system(size: 13, design: .monospaced)).foregroundStyle(Color.soft).textSelection(.enabled)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 14))
    }
}

/// CF-414: one line per repo once the delivery reached production: a link to its release, or why there is none, in amber.
private struct DeliveryReleasesBox: View {
    let rows: [DeliveryReleaseRow]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: row.repo).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.soft)
                    if let url = row.url {
                        Link(destination: url) { Text(verbatim: row.text) }.font(.system(size: 13))
                    } else {
                        Text(verbatim: row.text).font(.system(size: 13)).foregroundStyle(Color.amber)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 14))
    }
}
