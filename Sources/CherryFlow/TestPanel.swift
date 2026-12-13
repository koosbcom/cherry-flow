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
    case .local: return "locally"
    case .dev: return "on \(plan.stageName.isEmpty ? "dev" : plan.stageName)"
    case .prod: return "in \(plan.stageName.isEmpty ? "production" : plan.stageName)"
    case nil: return plan.stageName.isEmpty || plan.stageName == "production" ? "in production" : "on \(plan.stageName)"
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
    /// Brings a scenario's row into view, in the scroll view around the panel.
    var scrollTo: (String) -> Void = { _ in }
    @Environment(AppModel.self) private var model

    /// The id a scenario's row carries, for `scrollTo`.
    static func rowID(_ scenario: String) -> String { "test-scenario-" + scenario }

    var body: some View {
        let plan = self.plan ?? model.testPlan(deliverable)
        let run = currentRun(deliverable.testRun, plan)
        switch plan.phase {
        case .testing:
            TestingPanel(deliverable: deliverable, plan: plan, run: run, outcome: CherryCore.testOutcome(run, plan: plan), scrollTo: scrollTo)
        case .preview(let place):
            if !place.isEmpty && !plan.items.isEmpty { TestPreview(place: place, items: plan.items) }
        }
    }
}

// MARK: Testing

private struct TestingPanel: View {
    let deliverable: Deliverable
    let plan: TestPlan
    let run: TestRun?
    let outcome: TestOutcome
    let scrollTo: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    /// The suggested sentences as he edits them, by scenario id.
    @State private var edits: [String: String] = [:]

    private var id: String { deliverable.id }

    var body: some View {
        let suggested = plan.items.contains { $0.suggested }
        VStack(alignment: .leading, spacing: 16) {
            PanelHeader(plan: plan, checked: checkedCount(run, plan))
            if let why = run?.resetBecause, !why.isEmpty {
                Text(why).font(.system(size: 14, weight: .medium)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
            if model.testPanel.suggesting.contains(id) {
                Helping(text: "A helper is suggesting what to test")
            } else if plan.items.isEmpty && model.testPanel.problems[id] == nil {
                // No scenarios yet and no helper at work: never approved blind, so he can start one.
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("This deliverable has no scenarios yet. A helper suggests them.").font(.system(size: 13)).foregroundStyle(Color.soft)
                    Button("Suggest them now") { model.retryWording(id) }.buttonStyle(.bordered)
                }
            }
            BeforeYouStart(deliverable: deliverable, plan: plan)
            if !plan.steps.isEmpty { StepList(steps: plan.steps) }
            if suggested {
                HStack(spacing: 10) {
                    Text("Suggested by a helper — edit them, then Keep").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.amber)
                    Spacer(minLength: 6)
                    Button("Keep these") { keep() }
                        .buttonStyle(.borderedProminent).tint(Color.cherry)
                        .disabled(plan.items.allSatisfy { trimmed(edits[$0.id] ?? $0.text).isEmpty })
                }
                .padding(12)
                .background(Color.amber.opacity(0.12), in: .rect(cornerRadius: 12))
            }
            if model.testPanel.wording.contains(id) { Helping(text: "A helper is adding what to look for") }
            if let problem = model.testPanel.problems[id] {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(problem).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                    Button("Try again") { model.retryWording(id) }.buttonStyle(.bordered)
                }
            }
            if plan.items.contains(where: { $0.lookFor != nil }) {
                Text("The “Look for” lines are worded by a helper.").font(.system(size: 12)).foregroundStyle(Color.soft)
            }
            ForEach(plan.items) { item in
                ScenarioRow(deliverable: deliverable, item: item, check: run?.checks.first(where: { $0.scenario == item.id }),
                            sentence: item.suggested ? sentence(item) : nil)
                    .id(TestPanel.rowID(item.id))
            }
            TechnicalDetails(plan: plan)
            // While scenarios are only suggested, Keep these is the one action.
            if !plan.items.isEmpty && !suggested { DecisionBar(deliverable: deliverable, plan: plan, run: run, outcome: outcome, scrollTo: scrollTo) }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(badge).font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.cherry.opacity(0.4), in: .capsule)
                Spacer(minLength: 6)
                if !plan.items.isEmpty {
                    Text("\(checked) of \(plan.items.count) checked").font(.system(size: 13)).foregroundStyle(Color.soft).monospacedDigit()
                }
            }
            Text("Test it \(testPlace(plan))").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
        }
    }

    private var badge: String {
        guard let stage = plan.stage else { return "Production rollout" }
        let env = plan.stageName.isEmpty ? stage.rawValue : plan.stageName
        let name: String = stage == .local ? "Local" : env.prefix(1).uppercased() + String(env.dropFirst())
        return plan.round > 1 ? "\(name), round \(plan.round)" : name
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
                Text("Before you start").font(.system(size: 14, weight: .semibold))
                ForEach(plan.needs, id: \.self) { need in
                    Toggle(isOn: Binding(get: { ticked.contains(need) }, set: { tick(need, $0) })) {
                        Text(need).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(.checkbox)
                }
                if let start = startCommands(plan).first {
                    // Step 12b: the first command starts the test. Opening the link instead could skip its flags (such as --sample).
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Start the test: paste this in Terminal").font(.system(size: 13, weight: .medium)).padding(.top, 4)
                        CommandBox(command: start)
                    }
                }
                if let link = plan.link, startCommands(plan).isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Button("Open it…") { model.openTestLink(deliverable) }.buttonStyle(.bordered)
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
                Text("Answers")
            }
            .font(.system(size: 13))
        case .noAnswer(let why):
            Text("No answer: \(why)").font(.system(size: 13)).foregroundStyle(Color.amber).lineLimit(2)
        case .checking:
            Text("Checking…").font(.system(size: 13)).foregroundStyle(Color.soft)
        case .notCheckedHTTP:
            Text("Not checked (http)").font(.system(size: 13)).foregroundStyle(Color.soft)
        case .notChecked, .notWeb:
            EmptyView()
        }
    }
}

private struct StepList: View {
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Steps").font(.system(size: 14, weight: .semibold))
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
private struct CommandBox: View {
    let command: String
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(command).font(.system(size: 12.5, design: .monospaced)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { copy() } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc").frame(minWidth: 64) }
                .buttonStyle(.bordered).controlSize(.small)
                .help("Copy this command, then paste it in Terminal")
                .accessibilityLabel(copied ? "Copied" : "Copy the command")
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
                    TextField("The scenario", text: sentence, axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 15, weight: .semibold)).lineLimit(1...4)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.amber.opacity(0.6)) }
                } else {
                    Text(item.text).font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            line("Do:", item.tryText)
            line("You should see:", item.expect)
            line("Look for:", item.lookFor)
            HStack(spacing: 8) {
                choice(.works, "Works", "checkmark.circle", Color.live)
                choice(.doesntWork, "Doesn't work", "xmark.circle", Color.amber)
                choice(.couldntTry, "Couldn't try", "questionmark.circle", Color.soft)
            }
            .disabled(item.suggested)
            .padding(.top, 2)
            if result == .doesntWork {
                note(title: "What did you see?", prompt: "What happened instead", required: true)
                Shots(deliverable: deliverable, scenario: item.id, paths: check?.screenshots ?? [])
            } else if result == .couldntTry {
                note(title: "Why? (optional)", prompt: "The iPad is not here, the account is missing…", required: false)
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
        .help(on ? "Click again to set it back to Not tested" : title)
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
                Text("Needed before you can send it back.").font(.system(size: 12)).foregroundStyle(Color.amber)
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
        case .notTested: "Not tested"
        case .works: "Works"
        case .doesntWork: "Doesn't work"
        case .couldntTry: "Couldn't try"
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
                                .accessibilityLabel("Remove this screenshot")
                                .help("Remove")
                                .padding(4)
                            }
                        }
                    }
                }
                .scrollIndicators(.automatic)
            }
            HStack(spacing: 8) {
                Text("Drop screenshots here, or").font(.system(size: 13)).foregroundStyle(Color.soft)
                Button("Paste") { paste() }.buttonStyle(.bordered)
                Button("Choose…") { add(chooseImages()) }.buttonStyle(.bordered)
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
        problem = images.count < urls.count ? "Only pictures can be added." : nil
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
        problem = "There is no picture to paste. Copy a screenshot first."
    }
}

private func isImage(_ url: URL) -> Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false }

@MainActor private func chooseImages() -> [URL] {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [.image]
    panel.message = "Choose screenshots of what you saw"
    panel.prompt = "Add"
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
        .accessibilityLabel("Screenshot \((path as NSString).lastPathComponent)")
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
            DisclosureGroup("What the agent says it did", isExpanded: $open) {
                VStack(alignment: .leading, spacing: 8) {
                    if let evidence = item.evidence {
                        Text(evidence).font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    ForEach(Array(item.proof.enumerated()), id: \.offset) { _, p in proof(p) }
                    Text("This is the agent's claim. Check it yourself above.").font(.system(size: 12)).foregroundStyle(Color.soft)
                }
                .padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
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
                    .help("Open the screenshot")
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
        DisclosureGroup("Technical details", isExpanded: $open) {
            VStack(alignment: .leading, spacing: 6) {
                if plan.pins.isEmpty {
                    Text("The stage note names no pins.").foregroundStyle(Color.soft)
                } else {
                    ForEach(plan.pins, id: \.self) { Text($0).font(.system(size: 12, design: .monospaced)).textSelection(.enabled) }
                }
                Text("Round \(plan.round)").foregroundStyle(Color.soft)
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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
    let scrollTo: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var without = false
    @State private var reason = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            switch outcome {
            case .untested(let ids):
                HStack(spacing: 10) {
                    if let next = ids.first {
                        Button("Continue: \(next)") { scrollTo(next) }.buttonStyle(.borderedProminent).tint(Color.cherry)
                    }
                    Button(approveTitle) {}.buttonStyle(.bordered).disabled(true).help("Give every scenario a result first.")
                }
                Text(ids.count == 1 ? "1 scenario has no result yet." : "\(ids.count) scenarios have no result yet.").font(.system(size: 13)).foregroundStyle(Color.soft)
            case .allWork:
                Button(approveTitle) { model.approveTested(deliverable.id) }.buttonStyle(.borderedProminent).tint(Color.cherry)
            case .someCouldntTry(let ids):
                HStack(spacing: 10) {
                    if !without {
                        Button("Approve without \(names(ids))…") { without = true }.buttonStyle(.borderedProminent).tint(Color.cherry)
                    }
                    Text("Or keep it for later: your results are saved.").font(.system(size: 13)).foregroundStyle(Color.soft)
                }
                if without {
                    HStack(alignment: .top, spacing: 8) {
                        TextField("Why is it fine without \(names(ids))?", text: $reason, axis: .vertical)
                            .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...3)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Color.black.opacity(0.35), in: .rect(cornerRadius: 10))
                            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.25)) }
                        Button("Approve without \(names(ids))") { model.approveTested(deliverable.id, without: trimmed(reason)) }
                            .buttonStyle(.borderedProminent).tint(Color.cherry).disabled(trimmed(reason).isEmpty)
                        Button("Cancel") { without = false }.buttonStyle(.bordered)
                    }
                    .transition(.opacity)
                }
            case .someDontWork(let ids):
                Button(ids.count == 1 ? "Send back (1 doesn't work)" : "Send back (\(ids.count) don't work)") { model.sendBack(deliverable.id) }
                    .buttonStyle(.borderedProminent).tint(Color.cherry).disabled(missingNotes)
                if missingNotes {
                    Text("Write what you saw for every scenario that doesn't work.").font(.system(size: 13)).foregroundStyle(Color.amber)
                }
                Text(deliverable.stages.isEmpty ? "Cherry Flow writes one fix card from your notes."
                     : "Cherry Flow writes one fix card from your notes. The stages start again when it is done.")
                    .font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(.large)
        .animation(Motion.a(Motion.morph, still), value: without)
        .onChange(of: outcome) { _, _ in without = false }
    }

    /// "Approve staging (cherry-flow@abc1234)", or "It's good" without stages.
    private var approveTitle: String {
        guard plan.stage != nil else { return "It's good" }
        let pins = shortPins(plan.pins)
        return pins.isEmpty ? "Approve \(plan.stageName)" : "Approve \(plan.stageName) (\(pins))"
    }

    /// A scenario that doesn't work still has no "What did you see?".
    private var missingNotes: Bool {
        let ids = Set(plan.items.map(\.id))
        return run?.checks.contains { ids.contains($0.scenario) && $0.result == .doesntWork && trimmed($0.saw).isEmpty } ?? false
    }

    private func names(_ ids: [String]) -> String { ids.joined(separator: ", ") }
}

// MARK: Preview

/// Before a stage waits for him: the scenarios, greyed, and where he will try them.
private struct TestPreview: View {
    let place: String
    let items: [TestPlan.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What you'll test").font(.system(size: 14, weight: .semibold))
            Text("When it's ready, you'll try these \(place).").font(.system(size: 13)).foregroundStyle(Color.soft)
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    IDChip(id: item.id)
                    Text(item.text).font(.system(size: 14)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: .rect(cornerRadius: 16))
    }
}
