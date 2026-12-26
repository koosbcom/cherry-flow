import AppKit
import CherryCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Step 12, part C: the test panel at the top of a deliverable (specs/step-12-test-panel-decisions.md).
// Content, not chrome: plain fills, never glass. Buttons here are bordered, with one prominent action at a time.

/// Where the plan is tried, in words: "locally", "on staging", "in production".
func testPlace(_ plan: TestPlan) -> String {
    switch plan.stage {
    case .local: return String(localized: "locally", table: "Deliverables", bundle: .cherry)
    case .dev: return String(localized: "on \(plan.stageName.isEmpty ? "dev" : plan.stageName)", table: "Deliverables", bundle: .cherry)
    case .prod: return plan.stageName.isEmpty || (plan.defaultStageName && plan.stageName == "production")
        ? String(localized: "in production", table: "Deliverables", bundle: .cherry)
        : String(localized: "in \(plan.stageName)", table: "Deliverables", bundle: .cherry)
    case nil: return plan.stageName.isEmpty || (plan.defaultStageName && plan.stageName == "production")
        ? String(localized: "in production", table: "Deliverables", bundle: .cherry)
        : String(localized: "on \(plan.stageName)", table: "Deliverables", bundle: .cherry)
    }
}

/// Display name of a stage, localizing Cherry Flow's generated defaults ("local", "production")
/// while preserving configured environment names (including one explicitly named "production").
func shownStageName(_ stage: StageKind, _ name: String, isDefault: Bool, capitalized: Bool = false) -> String {
    switch stage {
    case .local:
        return capitalized
            ? String(localized: "Local", table: "Deliverables", bundle: .cherry)
            : String(localized: "local", table: "Deliverables", bundle: .cherry)
    case .prod:
        if name.isEmpty || (isDefault && name == "production") {
            return capitalized
                ? String(localized: "Production", table: "Deliverables", bundle: .cherry)
                : String(localized: "production", table: "Deliverables", bundle: .cherry)
        }
        return capitalized ? name.prefix(1).uppercased() + String(name.dropFirst()) : name
    case .dev:
        let env = name.isEmpty ? "dev" : name
        return capitalized ? env.prefix(1).uppercased() + String(env.dropFirst()) : env
    }
}

/// His run, when it belongs to this plan's stage and round.
func currentRun(_ run: TestRun?, _ plan: TestPlan) -> TestRun? {
    guard let run, run.stage == plan.stage, run.round == plan.round else { return nil }
    return run
}

/// How many of the plan's scenarios have a result.
func checkedCount(_ run: TestRun?, _ plan: TestPlan) -> Int {
    let ids = Set(plan.items.map(\.id))
    return currentRun(run, plan)?.checks.filter { ids.contains($0.scenario) && $0.result != .notTested }.count ?? 0
}

private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

private let goodGreen = Color(red: 0.45, green: 0.86, blue: 0.52)

/// The plan for this deliverable: the panel while a stage waits for him, a greyed preview before.
struct TestPanel: View {
    let deliverable: Deliverable
    /// The plan, when the caller built it already. Built here otherwise.
    var plan: TestPlan? = nil
    /// Brings a scenario's row into view, in the scroll view around the panel. Takes the raw scenario id ("S1");
    /// the caller applies `rowID` once, the same id the row carries.
    var scrollTo: (String) -> Void = { _ in }
    @Environment(AppModel.self) private var model
    @State private var open = true
    /// Kept above `TestingPanel` so closing and reopening preserves edited suggestions and the "approve without" draft.
    @State private var edits: [String: String] = [:]
    @State private var without = false
    @State private var reason = ""

    /// The id a scenario's row carries, for `scrollTo`.
    static func rowID(_ scenario: String) -> String { "test-scenario-" + scenario }

    var body: some View {
        let plan = self.plan ?? model.testPlan(deliverable)
        let run = currentRun(deliverable.testRun, plan)
        if let pending = model.singlePRRolloutPending(deliverable) {
            VStack(alignment: .leading, spacing: 16) {
                SinglePRRolloutPanel(deliverable: deliverable, pending: pending)
                if plan.phase == .testing, plan.stage != .prod { testing(plan, run) }
            }
        } else if model.singlePRRolloutLoading(deliverable) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Reading the single PR rollout card", tableName: "SinglePRRollout", bundle: .cherry)
                        .font(.system(size: 13)).foregroundStyle(Color.soft)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 16))
                if plan.phase == .testing, plan.stage != .prod { testing(plan, run) }
            }
        } else {
            switch plan.phase {
            case .testing:
                testing(plan, run)
            case .preview(let place):
                // An accepted deliverable has no place left to test it, but its scenarios still show, read only.
                // Once accepted, the last saved results show as they were: no stage is current any more to match them against.
                if !plan.items.isEmpty { TestPreview(place: place.isEmpty ? nil : testPlace(plan), plan: plan, run: scenarioCardsRun(deliverable, plan: plan)) }
            }
        }
    }

    /// The testing panel, or its collapsed header once dismissed; shared by the rollout and plain paths.
    @ViewBuilder
    private func testing(_ plan: TestPlan, _ run: TestRun?) -> some View {
        if open {
            TestingPanel(
                deliverable: deliverable,
                plan: plan,
                run: run,
                outcome: CherryCore.testOutcome(run, plan: plan),
                edits: $edits,
                without: $without,
                reason: $reason,
                scrollTo: scrollTo,
                close: { open = false }
            )
            // Stays registered so the stack knows it is there, but only its title or arrow closes it (CF-393).
            .dismissOnOutsideClick(
                id: "test-panel-\(deliverable.id)",
                isPresented: { open && !model.featureOpen && !model.addingProject },
                kind: .overlay,
                zOrder: PanelLayer.inlinePanel,
                canDismiss: { false }
            ) {
                open = false
            }
        } else {
            Button { open = true } label: {
                HStack(alignment: .center, spacing: 12) {
                    PanelHeader(plan: plan, checked: checkedCount(run, plan))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.soft)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(SoftButton(radius: 18, base: 0.05))
        }
    }
}

// MARK: Testing

private struct TestingPanel: View {
    let deliverable: Deliverable
    let plan: TestPlan
    let run: TestRun?
    let outcome: TestOutcome
    @Binding var edits: [String: String]
    @Binding var without: Bool
    @Binding var reason: String
    let scrollTo: (String) -> Void
    /// Collapses the panel; the title and arrow are the only way to close it.
    let close: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still

    private var id: String { deliverable.id }

    var body: some View {
        let suggested = plan.items.contains { $0.suggested }
        VStack(alignment: .leading, spacing: 16) {
            PanelHeader(plan: plan, checked: checkedCount(run, plan), close: close)
            if let why = run?.resetBecause, !why.isEmpty {
                Text(shownResetBecause(why)).font(.system(size: 14, weight: .medium)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
            if model.testPanel.suggesting.contains(id) {
                Helping(text: String(localized: "A helper is suggesting what to test", table: "Deliverables", bundle: .cherry))
            } else if plan.items.isEmpty && model.testPanel.problems[id] == nil {
                // No scenarios yet and no helper at work: never approved blind, so he can start one.
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("This deliverable has no scenarios yet. A helper suggests them.", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
                    Button { model.retryWording(id) } label: { Text("Suggest them now", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.bordered)
                }
            }
            BeforeYouStart(deliverable: deliverable, plan: plan)
            if !plan.steps.isEmpty { StepList(steps: plan.steps) }
            if suggested {
                HStack(spacing: 10) {
                    Text("Suggested by a helper — edit them, then Keep", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.amber)
                    Spacer(minLength: 6)
                    Button { keep() } label: { Text("Keep these", tableName: "Deliverables", bundle: .cherry) }
                        .buttonStyle(.borderedProminent).tint(Color.cherry)
                        .disabled(plan.items.allSatisfy { trimmed(edits[$0.id] ?? $0.text).isEmpty })
                }
                .padding(12)
                .background(Color.amber.opacity(0.12), in: .rect(cornerRadius: 12))
            }
            if model.testPanel.wording.contains(id) { Helping(text: String(localized: "A helper is adding what to look for", table: "Deliverables", bundle: .cherry)) }
            if let problem = model.testPanel.problems[id] {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                    Button { model.retryWording(id) } label: { Text("Try again", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.bordered)
                }
            }
            if plan.items.contains(where: { $0.lookFor != nil }) {
                Text("The “Look for” lines are worded by a helper.", tableName: "Deliverables", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
            }
            if !plan.items.isEmpty { ScenarioCardGrid(cards: scenarioCards(plan: plan, run: run), scrollTo: scrollTo) }
            ForEach(plan.items) { item in
                ScenarioRow(deliverable: deliverable, item: item, check: run?.checks.first(where: { $0.scenario == item.id }),
                            sentence: item.suggested ? sentence(item) : nil)
                    .id(TestPanel.rowID(item.id))
            }
            TechnicalDetails(plan: plan)
            // While scenarios are only suggested, Keep these is the one action.
            if !plan.items.isEmpty && !suggested { DecisionBar(deliverable: deliverable, plan: plan, run: run, outcome: outcome, without: $without, reason: $reason, scrollTo: scrollTo) }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 18))
        .animation(Motion.a(Motion.move, still), value: plan)
    }

    private func sentence(_ item: TestPlan.Item) -> Binding<String> {
        Binding(get: { edits[item.id] ?? item.text }, set: { edits[item.id] = $0 })
    }

    /// Keeps the sentences that are not empty, numbered again from S1.
    private func keep() {
        let texts = plan.items.map { trimmed(edits[$0.id] ?? $0.text) }.filter { !$0.isEmpty }
        let kept = texts.enumerated().map { AcceptanceScenario(id: "S\($0.offset + 1)", text: $0.element) }
        model.keepScenarios(id, kept)
        edits = [:]
    }
}

/// The stage badge, the title and how many have a result.
private struct PanelHeader: View {
    let plan: TestPlan
    let checked: Int
    /// Set on the open panel: only the title and the arrow call it, never the badge, the count or the space between (CF-393).
    var close: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(badge).font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.cherry.opacity(0.4), in: .capsule)
                Spacer(minLength: 6)
                if !plan.items.isEmpty {
                    Text("\(checked) of \(plan.items.count) checked", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft).monospacedDigit()
                }
            }
            if let close {
                HStack(alignment: .center, spacing: 12) {
                    Button(action: close) { title }.buttonStyle(.plain)
                    Spacer(minLength: 6)
                    Button(action: close) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.soft)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    // The title button already reads out and closes the panel.
                    .accessibilityHidden(true)
                }
            } else {
                title
            }
        }
    }

    private var title: some View {
        Text("Test it \(testPlace(plan))", tableName: "Deliverables", bundle: .cherry).font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private var badge: String {
        guard let stage = plan.stage else { return String(localized: "Production rollout", table: "Deliverables", bundle: .cherry) }
        let name = shownStageName(stage, plan.stageName, isDefault: plan.defaultStageName, capitalized: true)
        return plan.round > 1 ? String(localized: "\(name), round \(plan.round)", table: "Deliverables", bundle: .cherry) : name
    }
}

/// What he needs (ticked here only, never saved), and the link.
private struct BeforeYouStart: View {
    let deliverable: Deliverable
    let plan: TestPlan
    @Environment(AppModel.self) private var model
    @State private var ticked: Set<String> = []

    var body: some View {
        if !plan.needs.isEmpty || plan.link != nil || !startCommands(plan).isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Before you start", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold))
                ForEach(plan.needs, id: \.self) { need in
                    Toggle(isOn: Binding(get: { ticked.contains(need) }, set: { tick(need, $0) })) {
                        Text(need).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(.checkbox)
                }
                if let start = startCommands(plan).first {
                    // Step 12b: the first command starts the test. Opening the link instead could skip its flags (such as --sample).
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Start the test: paste this in Terminal", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13, weight: .medium)).padding(.top, 4)
                        CommandBox(command: start)
                    }
                }
                if let link = plan.link, startCommands(plan).isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Button { model.openTestLink(deliverable) } label: { Text("Open it…", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.bordered)
                        Text(link).font(.system(size: 13)).foregroundStyle(Color.soft).textSelection(.enabled).lineLimit(2)
                        Spacer(minLength: 6)
                        LinkStateView(state: model.linkState(deliverable))
                    }
                    .padding(.top, 4)
                    .task(id: link) { model.checkLink(deliverable) }
                }
            }
        }
    }

    private func tick(_ need: String, _ on: Bool) {
        if on { ticked.insert(need) } else { ticked.remove(need) }
    }
}

/// Whether the link answers, in words. Nothing when it is not a web address or not checked.
private struct LinkStateView: View {
    let state: LinkState

    var body: some View {
        switch state {
        case .answers:
            HStack(spacing: 6) {
                Circle().fill(goodGreen).frame(width: 7, height: 7).accessibilityHidden(true)
                Text("Answers", tableName: "Deliverables", bundle: .cherry)
            }
            .font(.system(size: 13))
        case .noAnswer(let why):
            Text("No answer: \(why)", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.amber).lineLimit(2)
        case .checking:
            Text("Checking…", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
        case .notCheckedHTTP:
            Text("Not checked (http)", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
        case .notChecked, .notWeb:
            EmptyView()
        }
    }
}

struct StepList: View {
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Steps", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                let parts = stepParts(step)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(i + 1).").foregroundStyle(Color.soft).monospacedDigit().frame(width: 24, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 6) {
                        if !parts.words.isEmpty { Text(parts.words).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                        ForEach(Array(parts.commands.enumerated()), id: \.offset) { _, command in CommandBox(command: command) }
                    }
                }
                .font(.system(size: 14))
            }
        }
    }
}

/// A command to paste in Terminal, whole, with a Copy button. Step 12b.
struct CommandBox: View {
    let command: String
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(command).font(.system(size: 12.5, design: .monospaced)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { copy() } label: { Label(copied ? String(localized: "Copied", table: "Deliverables", bundle: .cherry) : String(localized: "Copy", table: "Deliverables", bundle: .cherry), systemImage: copied ? "checkmark" : "doc.on.doc").frame(minWidth: 64) }
                .buttonStyle(.bordered).controlSize(.small)
                .help(String(localized: "Copy this command, then paste it in Terminal", table: "Deliverables", bundle: .cherry))
                .accessibilityLabel(copied ? String(localized: "Copied", table: "Deliverables", bundle: .cherry) : String(localized: "Copy the command", table: "Deliverables", bundle: .cherry))
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.12)) }
        .animation(Motion.a(Motion.snap, still), value: copied)
    }

    private func copy() {
        model.copy(command)
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.6)); copied = false }
    }
}

/// The scenario's id, as a small chip.
private struct IDChip: View {
    let id: String
    var body: some View {
        Text(id).font(.system(size: 12, weight: .semibold)).monospacedDigit()
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color.white.opacity(0.14), in: .capsule)
    }
}

/// A helper at work, in one quiet line. Never blocks the panel.
private struct Helping: View {
    let text: String
    var body: some View { HStack(spacing: 10) { Working(); Text(text).font(.system(size: 13)).foregroundStyle(Color.soft) } }
}

// MARK: One scenario

private struct ScenarioRow: View {
    let deliverable: Deliverable
    let item: TestPlan.Item
    let check: ScenarioCheck?
    /// The editable sentence while the scenario is only suggested.
    let sentence: Binding<String>?
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    /// What he saw (Doesn't work) or why (Couldn't try), as he types it.
    @State private var draft: String
    @FocusState private var typing: Bool

    init(deliverable: Deliverable, item: TestPlan.Item, check: ScenarioCheck?, sentence: Binding<String>?) {
        self.deliverable = deliverable; self.item = item; self.check = check; self.sentence = sentence
        _draft = State(initialValue: check?.saw ?? "")
    }

    private var result: ScenarioResult { check?.result ?? .notTested }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                IDChip(id: item.id)
                if let sentence {
                    TextField(String(localized: "The scenario", table: "Deliverables", bundle: .cherry), text: sentence, axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 15, weight: .semibold)).lineLimit(1...4)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.amber.opacity(0.6)) }
                } else {
                    Text(item.text).font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            line(String(localized: "Do:", table: "Deliverables", bundle: .cherry), item.tryText)
            line(String(localized: "You should see:", table: "Deliverables", bundle: .cherry), item.expect)
            line(String(localized: "Look for:", table: "Deliverables", bundle: .cherry), item.lookFor)
            HStack(spacing: 8) {
                choice(.works, String(localized: "Works", table: "Deliverables", bundle: .cherry), "checkmark.circle", Color.live)
                choice(.doesntWork, String(localized: "Doesn't work", table: "Deliverables", bundle: .cherry), "xmark.circle", Color.amber)
                choice(.couldntTry, String(localized: "Couldn't try", table: "Deliverables", bundle: .cherry), "questionmark.circle", Color.soft)
            }
            .disabled(item.suggested)
            .padding(.top, 2)
            if result == .doesntWork {
                note(title: String(localized: "What did you see?", table: "Deliverables", bundle: .cherry), prompt: String(localized: "What happened instead", table: "Deliverables", bundle: .cherry), required: true)
                Shots(deliverable: deliverable, scenario: item.id, paths: check?.screenshots ?? [])
            } else if result == .couldntTry {
                note(title: String(localized: "Why? (optional)", table: "Deliverables", bundle: .cherry), prompt: String(localized: "The iPad is not here, the account is missing…", table: "Deliverables", bundle: .cherry), required: false)
            }
            AgentSays(item: item)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.07), in: .rect(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.id): \(item.text)")
        .accessibilityValue(word(result))
        .animation(Motion.a(Motion.move, still), value: result)
        // Saved as he types, so Send back and Approve never miss the last keystrokes.
        .onChange(of: draft) { _, _ in save() }
        .onChange(of: typing) { _, now in if !now { save() } }
        .onChange(of: check?.saw ?? "") { _, saw in if !typing { draft = saw } }
    }

    @ViewBuilder private func line(_ label: String, _ text: String?) -> some View {
        if let text, !trimmed(text).isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label).fontWeight(.semibold).foregroundStyle(Color.soft).frame(width: 110, alignment: .leading)
                Text(text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            .font(.system(size: 14))
        }
    }

    private func choice(_ r: ScenarioResult, _ title: String, _ symbol: String, _ color: Color) -> some View {
        let on = result == r
        return Button { pick(r) } label: {
            Label(title, systemImage: on ? symbol + ".fill" : symbol)
                .font(.system(size: 13, weight: on ? Font.Weight.semibold : Font.Weight.regular))
                .padding(.horizontal, 11).padding(.vertical, 6)
        }
        .buttonStyle(ResultStyle(color: color, on: on))
        .accessibilityAddTraits(on ? .isSelected : [])
        .help(on ? String(localized: "Click again to set it back to Not tested", table: "Deliverables", bundle: .cherry) : title)
    }

    private func note(title: String, prompt: String, required: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold))
            TextField(prompt, text: $draft, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...4)
                .focused($typing)
                .onSubmit { save() }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(required && trimmed(draft).isEmpty ? Color.amber : Color.white.opacity(0.25)) }
                .accessibilityLabel(title)
            if required && trimmed(draft).isEmpty {
                Text("Needed before you can send it back.", tableName: "Deliverables", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.amber)
            }
        }
    }

    /// Clicking the chosen result again sets it back to Not tested.
    private func pick(_ r: ScenarioResult) {
        let next: ScenarioResult = result == r ? .notTested : r
        draft = ""
        model.mark(deliverable.id, scenario: item.id, next)
    }

    private func save() {
        guard result == .doesntWork || result == .couldntTry else { return }
        let text = trimmed(draft)
        guard text != (check?.saw ?? "") else { return }
        model.mark(deliverable.id, scenario: item.id, result, saw: text)
    }

    private func word(_ r: ScenarioResult) -> String {
        switch r {
        case .notTested: String(localized: "Not tested", table: "Deliverables", bundle: .cherry)
        case .works: String(localized: "Works", table: "Deliverables", bundle: .cherry)
        case .doesntWork: String(localized: "Doesn't work", table: "Deliverables", bundle: .cherry)
        case .couldntTry: String(localized: "Couldn't try", table: "Deliverables", bundle: .cherry)
        }
    }
}

/// A result button: a plain fill, tinted and filled when chosen. The words always say which one it is.
private struct ResultStyle: ButtonStyle {
    let color: Color
    let on: Bool
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration, color: color, on: on) }
    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        let color: Color
        let on: Bool
        @State private var over = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var still
        var body: some View {
            configuration.label
                .foregroundStyle(on ? Color.white : Color.soft)
                .background(on ? color.opacity(0.32) : Color.white.opacity(over ? 0.12 : 0.06), in: .capsule)
                .overlay { Capsule().strokeBorder(on ? color : Color.white.opacity(0.18), lineWidth: on ? 1.5 : 1) }
                .contentShape(.capsule)
                .focusRing(14)
                .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.8 : 1)
                .animation(Motion.a(Motion.snap, still), value: over)
                .onHover { over = $0 }
        }
    }
}

/// His screenshots for a scenario that doesn't work: dropped, pasted or chosen.
private struct Shots: View {
    let deliverable: Deliverable
    let scenario: String
    let paths: [String]
    @Environment(AppModel.self) private var model
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !paths.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(paths, id: \.self) { path in
                            ZStack(alignment: .topTrailing) {
                                Thumb(url: model.imageURL(path), path: path, height: 72)
                                Button { model.removeScreenshot(deliverable.id, scenario: scenario, path: path) } label: {
                                    Image(systemName: "xmark.circle.fill").font(.system(size: 16)).symbolRenderingMode(.palette).foregroundStyle(Color.white, Color.black.opacity(0.7))
                                }
                                .buttonStyle(PlainButton(radius: 9))
                                .accessibilityLabel(String(localized: "Remove this screenshot", table: "Deliverables", bundle: .cherry))
                                .help(String(localized: "Remove", table: "Deliverables", bundle: .cherry))
                                .padding(4)
                            }
                        }
                    }
                }
                .scrollIndicators(.automatic)
            }
            HStack(spacing: 8) {
                Text("Drop screenshots here, or", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
                Button { paste() } label: { Text("Paste", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.bordered)
                Button { add(chooseImages()) } label: { Text("Choose…", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.bordered)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
            if let problem { Text(problem).font(.system(size: 12)).foregroundStyle(Color.amber) }
        }
        .contentShape(.rect)
        .dropDestination(for: URL.self) { urls, _ in
            add(urls)
        }
    }

    private func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let images = urls.filter(isImage)
        for url in images { model.addScreenshot(deliverable.id, scenario: scenario, file: url) }
        problem = images.count < urls.count ? String(localized: "Only pictures can be added.", table: "Deliverables", bundle: .cherry) : nil
    }

    /// A PNG, a TIFF turned into a PNG, or copied image files.
    private func paste() {
        let board = NSPasteboard.general
        if let png = board.data(forType: .png) {
            model.addScreenshot(deliverable.id, scenario: scenario, png: png); problem = nil; return
        }
        if let tiff = board.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
            model.addScreenshot(deliverable.id, scenario: scenario, png: png); problem = nil; return
        }
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            add(urls); return
        }
        problem = String(localized: "There is no picture to paste. Copy a screenshot first.", table: "Deliverables", bundle: .cherry)
    }
}

private func isImage(_ url: URL) -> Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false }

@MainActor private func chooseImages() -> [URL] {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [.image]
    panel.message = String(localized: "Choose screenshots of what you saw", table: "Deliverables", bundle: .cherry)
    panel.prompt = String(localized: "Add", table: "Deliverables", bundle: .cherry)
    return panel.runModal() == .OK ? panel.urls : []
}

/// A small picture of a file, or its name when it can't be read.
private struct Thumb: View {
    let url: URL?
    let path: String
    var height: CGFloat = 72
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.medium).scaledToFit()
            } else {
                Text((path as NSString).lastPathComponent).font(.system(size: 11)).foregroundStyle(Color.soft).lineLimit(3).padding(6)
            }
        }
        .frame(minWidth: 60, maxWidth: height * 2.2)
        .frame(height: height)
        .background(Color.black.opacity(0.3), in: .rect(cornerRadius: 8))
        .clipShape(.rect(cornerRadius: 8))
        .task(id: url) {
            guard let url else { image = nil; return }
            let side = Int(height * 3)
            image = await Task.detached(priority: .utility) { thumbnail(url, maxPixels: side) }.value
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Screenshot \((path as NSString).lastPathComponent)", table: "Deliverables", bundle: .cherry))
    }
}

/// A small copy of an image file, read with ImageIO so a large screenshot is never decoded whole.
private func thumbnail(_ url: URL, maxPixels: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceThumbnailMaxPixelSize: maxPixels]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}

/// The stage agent's evidence and proof, one click down: a claim, not a result.
private struct AgentSays: View {
    let item: TestPlan.Item
    @Environment(AppModel.self) private var model
    @State private var open = false

    var body: some View {
        if item.evidence != nil || !item.proof.isEmpty {
            DisclosureGroup(isExpanded: $open) {
                VStack(alignment: .leading, spacing: 8) {
                    if let evidence = item.evidence {
                        Text(evidence).font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    ForEach(Array(item.proof.enumerated()), id: \.offset) { _, p in proof(p) }
                    Text("This is the agent's claim. Check it yourself above.", tableName: "Deliverables", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
                }
                .padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: { Text("What the agent says it did", tableName: "Deliverables", bundle: .cherry) }
            .font(.system(size: 13))
        }
    }

    @ViewBuilder private func proof(_ p: ProofItem) -> some View {
        switch p {
        case .text(let text):
            UpToHeight {
                ScrollView {
                    Text(text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }
            .frame(maxHeight: 180)
            .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 8))
        case .screenshot(let path):
            if let url = model.imageURL(path) {
                Button { model.open(url) } label: { Thumb(url: url, path: path, height: 120) }
                    .buttonStyle(PlainButton(radius: 8))
                    .help(String(localized: "Open the screenshot", table: "Deliverables", bundle: .cherry))
            } else {
                Text(path).font(.system(size: 12, design: .monospaced)).foregroundStyle(Color.soft).textSelection(.enabled)
            }
        }
    }
}

/// Pins and round, for when something looks wrong.
private struct TechnicalDetails: View {
    let plan: TestPlan
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 6) {
                if plan.pins.isEmpty {
                    Text("The stage note names no pins.", tableName: "Deliverables", bundle: .cherry).foregroundStyle(Color.soft)
                } else {
                    ForEach(plan.pins, id: \.self) { Text($0).font(.system(size: 12, design: .monospaced)).textSelection(.enabled) }
                }
                Text("Round \(plan.round)", tableName: "Deliverables", bundle: .cherry).foregroundStyle(Color.soft)
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text("Technical details", tableName: "Deliverables", bundle: .cherry) }
        .font(.system(size: 13))
    }
}

// MARK: Decision bar

/// The one action his results allow now.
private struct DecisionBar: View {
    let deliverable: Deliverable
    let plan: TestPlan
    let run: TestRun?
    let outcome: TestOutcome
    @Binding var without: Bool
    @Binding var reason: String
    let scrollTo: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            switch outcome {
            case .untested(let ids):
                HStack(spacing: 10) {
                    if let next = ids.first {
                        Button { scrollTo(next) } label: { Text("Continue: \(next)", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.borderedProminent).tint(Color.cherry)
                    }
                    Button(approveTitle) {}.buttonStyle(.bordered).disabled(true).help(String(localized: "Give every scenario a result first.", table: "Deliverables", bundle: .cherry))
                }
                (ids.count == 1 ? Text("1 scenario has no result yet.", tableName: "Deliverables", bundle: .cherry) : Text("\(ids.count) scenarios have no result yet.", tableName: "Deliverables", bundle: .cherry)).font(.system(size: 13)).foregroundStyle(Color.soft)
            case .allWork:
                Button(approveTitle) { model.approveTested(deliverable.id) }.buttonStyle(.borderedProminent).tint(Color.cherry)
            case .someCouldntTry(let ids):
                HStack(spacing: 10) {
                    if !without {
                        Button { without = true } label: { Text("Approve without \(names(ids))…", tableName: "Deliverables", bundle: .cherry) }.buttonStyle(.borderedProminent).tint(Color.cherry)
                    }
                    Text("Or keep it for later: your results are saved.", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
                }
                if without {
                    HStack(alignment: .top, spacing: 8) {
                        TextField(String(localized: "Why is it fine without \(names(ids))?", table: "Deliverables", bundle: .cherry), text: $reason, axis: .vertical)
                            .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...3)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 10))
                            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.25)) }
                        Button { model.approveTested(deliverable.id, without: trimmed(reason)) } label: { Text("Approve without \(names(ids))", tableName: "Deliverables", bundle: .cherry) }
                            .buttonStyle(.borderedProminent).tint(Color.cherry).disabled(trimmed(reason).isEmpty)
                        Button { without = false } label: { Text("Cancel", tableName: "Common", bundle: .cherry) }.buttonStyle(.bordered)
                    }
                    .transition(.opacity)
                }
            case .someDontWork(let ids):
                Button { model.sendBack(deliverable.id) } label: {
                    ids.count == 1 ? Text("Send back (1 doesn't work)", tableName: "Deliverables", bundle: .cherry) : Text("Send back (\(ids.count) don't work)", tableName: "Deliverables", bundle: .cherry)
                }
                    .buttonStyle(.borderedProminent).tint(Color.cherry).disabled(missingNotes)
                if missingNotes {
                    Text("Write what you saw for every scenario that doesn't work.", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.amber)
                }
                (deliverable.stages.isEmpty ? Text("Cherry Flow writes one fix card from your notes.", tableName: "Deliverables", bundle: .cherry)
                     : Text("Cherry Flow writes one fix card from your notes. The stages start again when it is done.", tableName: "Deliverables", bundle: .cherry))
                    .font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(.large)
        .animation(Motion.a(Motion.morph, still), value: without)
        .onChange(of: outcome) { _, _ in without = false }
    }

    /// "Approve staging (cherry-flow@abc1234)", or "It's good" without stages.
    private var approveTitle: String {
        guard let stage = plan.stage else { return String(localized: "It's good", table: "Deliverables", bundle: .cherry) }
        let name = shownStageName(stage, plan.stageName, isDefault: plan.defaultStageName)
        let pins = shortPins(plan.pins)
        return pins.isEmpty ? String(localized: "Approve \(name)", table: "Deliverables", bundle: .cherry) : String(localized: "Approve \(name) (\(pins))", table: "Deliverables", bundle: .cherry)
    }

    /// A scenario that doesn't work still has no "What did you see?".
    private var missingNotes: Bool {
        let ids = Set(plan.items.map(\.id))
        return run?.checks.contains { ids.contains($0.scenario) && $0.result == .doesntWork && trimmed($0.saw).isEmpty } ?? false
    }

    private func names(_ ids: [String]) -> String { ids.joined(separator: ", ") }
}

// MARK: Preview

/// Before a stage waits for him: the scenarios as cards, and where he will try them. Without a place (accepted), only the cards.
private struct TestPreview: View {
    let place: String?
    let plan: TestPlan
    let run: TestRun?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let place {
                Text("What you'll test", tableName: "Deliverables", bundle: .cherry).font(.system(size: 14, weight: .semibold))
                Text("When it's ready, you'll try these \(place).", tableName: "Deliverables", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
            } else {
                Text("Scenarios", tableName: "ScenarioCards", bundle: .cherry).font(.system(size: 14, weight: .semibold))
            }
            ScenarioCardGrid(cards: scenarioCards(plan: plan, run: run))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: .rect(cornerRadius: 16))
    }
}

// MARK: Scenario cards (CF-590)

/// Each scenario as a read-only card: id, short label, and its result's color and symbol, the same as the rows' buttons.
/// A click opens the full text. While testing, the popover's "Go to the test" brings the scenario's row into view.
struct ScenarioCardGrid: View {
    let cards: [ScenarioCard]
    /// Set only while a test runs; the rows are still where results are marked. Takes the raw scenario id ("S1"), never `rowID`.
    var scrollTo: ((String) -> Void)?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 200))], alignment: .leading, spacing: 8) {
            ForEach(cards) { card in
                let look = scenarioLook(card.result)
                FullTextTile(label: card.short.isEmpty ? card.id : "\(card.id) · \(card.short)", full: card.full.hasPrefix(card.id) ? card.full : "\(card.id) · \(card.full)",
                             max: scenarioCardLabelMax + card.id.count + 3, accent: look.color, symbol: look.symbol, spoken: look.word,
                             action: scrollTo.map { scrollTo in
                                 TileAction(title: String(localized: "Go to the test", table: "ScenarioCards", bundle: .cherry)) {
                                     // The caller turns the scenario's id into its row's id.
                                     scrollTo(card.id)
                                 }
                             }, alwaysOpens: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Scenarios", tableName: "ScenarioCards", bundle: .cherry))
    }
}

/// A result's color and symbol, as the chosen `ResultStyle` button in `ScenarioRow` shows them, and its name.
private func scenarioLook(_ result: ScenarioResult) -> (color: Color?, symbol: String, word: String) {
    switch result {
    case .notTested: (nil, "circle.dashed", String(localized: "Not tested", table: "ScenarioCards", bundle: .cherry))
    case .works: (Color.live, "checkmark.circle.fill", String(localized: "Works", table: "ScenarioCards", bundle: .cherry))
    case .doesntWork: (Color.amber, "xmark.circle.fill", String(localized: "Doesn't work", table: "ScenarioCards", bundle: .cherry))
    case .couldntTry: (Color.soft, "questionmark.circle.fill", String(localized: "Couldn't try", table: "ScenarioCards", bundle: .cherry))
    }
}

// MARK: Single PR Rollout (CF-279)

/// Production rollout card asking to approve the single PR: shows PR links, checks, conflicts, optional GitHub review,
/// rules, per-task summaries, Approve PR (disabled without `canApprove`) and Request changes (requires text).
private struct SinglePRRolloutPanel: View {
    let deliverable: Deliverable
    let pending: PendingSinglePRRollout
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var askingChanges = false
    @State private var changesText = ""

    private var choice: SinglePRRolloutView { pending.choice }

    var body: some View {
        let sending = model.singlePRRolloutSending(deliverable)
        let sent = model.singlePRRolloutSent(deliverable)
        let changesProblem = askingChanges ? model.singlePRChangesValidationProblem(deliverable, text: changesText) : nil
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Single PR", tableName: "SinglePRRollout", bundle: .cherry)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.cherry.opacity(0.4), in: .capsule)
                Text("Approve single PR", tableName: "SinglePRRollout", bundle: .cherry)
                    .font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
            }

            if !choice.prs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(choice.prs.enumerated()), id: \.offset) { _, pr in
                        let label = "\(pr.repo)#\(pr.number)@\(String(pr.sha.prefix(7)))"
                        if let url = choice.link(for: pr) {
                            Link(destination: url) { Text(verbatim: label) }
                                .font(.system(size: 14, design: .monospaced))
                        } else {
                            Text(verbatim: label).font(.system(size: 14, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
            }

            rolloutLines(choice.invalid, okColor: Color.amber)
            rolloutLines(choice.checks, okColor: goodGreen)
            rolloutLines(choice.conflicts, okColor: Color.amber)
            rolloutLines(choice.reviews, okColor: Color.soft)
            rolloutLines(choice.rules, okColor: Color.soft)

            if !choice.tasks.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Tasks", tableName: "SinglePRRollout", bundle: .cherry).font(.system(size: 14, weight: .semibold))
                    ForEach(Array(choice.tasks.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(verbatim: line.label).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.soft)
                            Text(verbatim: line.value).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                    }
                }
            }

            if deliverable.hasActiveFix {
                Text("A fix is already under way for this deliverable. Wait for it before asking for more changes.", tableName: "SinglePRRollout", bundle: .cherry)
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }

            if !choice.canApprove {
                Text("Resolve failing checks, conflicts, or requested changes before approving.", tableName: "SinglePRRollout", bundle: .cherry)
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            if sent {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("PR approval sent. Waiting for merge and deploy.", tableName: "SinglePRRollout", bundle: .cherry)
                        .font(.system(size: 13)).foregroundStyle(Color.soft)
                }
            } else if sending {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Sending to the rollout card...", tableName: "SinglePRRollout", bundle: .cherry)
                        .font(.system(size: 13)).foregroundStyle(Color.soft)
                }
            } else {
                HStack(spacing: 10) {
                    Button { model.approveSinglePRRollout(deliverable.id, expected: pending) } label: {
                        Text("Approve PR", tableName: "SinglePRRollout", bundle: .cherry)
                    }
                    .buttonStyle(.borderedProminent).tint(Color.cherry)
                    .disabled(!choice.canApprove || sending)

                    if !askingChanges {
                        Button { askingChanges = true } label: {
                            Text("Request changes", tableName: "SinglePRRollout", bundle: .cherry)
                        }
                        .buttonStyle(.bordered)
                        .disabled(sending || deliverable.hasActiveFix)
                    }
                }
                .controlSize(.large)

                if askingChanges {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 8) {
                            TextField(String(localized: "What should change in this PR?", table: "SinglePRRollout", bundle: .cherry), text: $changesText, axis: .vertical)
                                .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...4)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 10))
                                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.25)) }
                            Button {
                                let text = trimmed(changesText)
                                guard !text.isEmpty else { return }
                                model.requestSinglePRChanges(deliverable.id, text: text, expected: pending) { ok in
                                    if ok {
                                        changesText = ""
                                        askingChanges = false
                                    }
                                }
                            } label: {
                                Text("Send change request", tableName: "SinglePRRollout", bundle: .cherry)
                            }
                            .buttonStyle(.borderedProminent).tint(Color.cherry)
                            .disabled(trimmed(changesText).isEmpty || changesProblem != nil || sending || deliverable.hasActiveFix)
                            Button { askingChanges = false } label: {
                                Text("Cancel", tableName: "Common", bundle: .cherry)
                            }
                            .buttonStyle(.bordered)
                        }
                        .controlSize(.large)
                        if let changesProblem {
                            Text(verbatim: changesProblem)
                                .font(.system(size: 13))
                                .foregroundStyle(Color.amber)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .transition(.opacity)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 18))
        .animation(Motion.a(Motion.morph, still), value: askingChanges)
        .onChange(of: deliverable.id) { _, _ in askingChanges = false; changesText = "" }
    }

    @ViewBuilder
    private func rolloutLines(_ lines: [SinglePRRolloutLine], okColor: Color) -> some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: line.label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(line.isProblem ? Color.amber : Color.soft)
                        Text(verbatim: line.value)
                            .font(.system(size: 13))
                            .foregroundStyle(line.isProblem ? Color.amber : okColor)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}
