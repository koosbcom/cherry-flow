import CherryCore
import SwiftUI

// Part C: how explanations look. Content, not chrome: every fill here is solid, never glass (HIG: no Liquid Glass in the content
// layer). Who said what is always written out and spoken first, never told by colour or side alone.

/// Who said something on the Decisions screen. Shown as a label and spoken first, never told by colour or side alone.
enum Speaker: Equatable {
    case you, builder, verifier, decider, dispatcher, helper
    var name: String {
        switch self {
        case .you: "You"
        case .builder: "Builder"
        case .verifier: "Verifier"
        case .decider: "Decider"
        case .dispatcher: "Dispatcher"
        case .helper: "Helper"
        }
    }

    /// The SF Symbol beside the name. Decoration only: the name is always written next to it.
    var symbol: String {
        switch self {
        case .you: "person.fill"
        case .builder: "hammer.fill"
        case .verifier: "checkmark.seal.fill"
        case .decider: "scalemass.fill"
        case .dispatcher: "gearshape.fill"
        case .helper: "text.bubble.fill"
        }
    }
}

// MARK: Colours of this file

private enum Ink {
    /// Your messages: a deeper cherry than the button red, so white text is 8:1 and Color.soft still 5.6:1.
    static let you = Color(red: 0.62, green: 0.05, blue: 0.13)
    /// Everyone else's messages, and cards inside a message or a brief.
    static let other = Color.panelRaised
    static let good = Color(red: 0.45, green: 0.86, blue: 0.52)
    static let bad = Color.cherryLight
    static let warn = Color.amber
    /// Diff lines, solid so they read the same with or without transparency.
    static let added = Color(red: 0.10, green: 0.24, blue: 0.13)
    static let removed = Color(red: 0.30, green: 0.08, blue: 0.11)
    static let code = Color(white: 0.05)

    static func border(_ contrast: ColorSchemeContrast) -> Color { Color.white.opacity(contrast == .increased ? 0.5 : 0.12) }
}

private extension Tone {
    var color: Color {
        switch self {
        case .good: Ink.good
        case .warn: Ink.warn
        case .bad: Ink.bad
        case .neutral: Color.soft
        }
    }
    var symbol: String {
        switch self {
        case .good: "checkmark.circle.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .bad: "xmark.octagon.fill"
        case .neutral: "info.circle.fill"
        }
    }
    var word: String {
        switch self {
        case .good: "Good"
        case .warn: "Warning"
        case .bad: "Problem"
        case .neutral: "Note"
        }
    }
}

private extension StepState {
    var color: Color {
        switch self {
        case .done: Ink.good
        case .now: Color.live
        case .next: Color.soft
        case .blocked: Ink.warn
        }
    }
    var symbol: String {
        switch self {
        case .done: "checkmark.circle.fill"
        case .now: "circle.inset.filled"
        case .next: "circle"
        case .blocked: "exclamationmark.circle.fill"
        }
    }
    var word: String {
        switch self {
        case .done: "Done"
        case .now: "Now"
        case .next: "Next"
        case .blocked: "Blocked"
        }
    }
}

private extension CheckState {
    var color: Color {
        switch self {
        case .pass: Ink.good
        case .fail: Ink.bad
        case .unknown: Color.soft
        }
    }
    var symbol: String {
        switch self {
        case .pass: "checkmark.circle.fill"
        case .fail: "xmark.circle.fill"
        case .unknown: "questionmark.circle"
        }
    }
    var word: String {
        switch self {
        case .pass: "Passed"
        case .fail: "Failed"
        case .unknown: "Not checked"
        }
    }
}

// MARK: One message

/// One message: the speaker's label and symbol, then the content on a solid fill. Yours sits on the right.
/// VoiceOver reads it as one element starting with "<name> said:" and `spoken`.
struct MessageRow<Content: View>: View {
    let speaker: Speaker
    var detail: String? = nil
    var spoken: String
    @ViewBuilder var content: Content

    @Environment(\.colorSchemeContrast) private var contrast

    private var mine: Bool { speaker == .you }

    var body: some View {
        HStack(spacing: 0) {
            if mine { Spacer(minLength: 48) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 6) {
                header
                bubble
            }
            .frame(maxWidth: 560, alignment: mine ? .trailing : .leading)
            if !mine { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(speaker.name) said: \(spoken)")
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: speaker.symbol).font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
            Text(speaker.name).font(.system(size: 12, weight: .semibold))
            if let detail, !detail.isEmpty {
                Text(detail).font(.system(size: 12)).foregroundStyle(Color.soft).lineLimit(1)
            }
        }
        .foregroundStyle(mine ? Color.cherryLight : Color.soft)
        .padding(.horizontal, 4)
    }

    private var bubble: some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        let edge = mine ? Color.white.opacity(contrast == .increased ? 0.6 : 0.0) : Ink.border(contrast)
        return content
            .font(.system(size: 14))
            .lineSpacing(3)
            .foregroundStyle(mine ? Color.white : Color.primary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 11)
            .background(mine ? Ink.you : Ink.other, in: shape)
            .overlay { shape.strokeBorder(edge, lineWidth: 1).allowsHitTesting(false) }
    }
}

// MARK: Blocks

/// Blocks drawn with the app's own views.
struct ExplainBlocksView: View {
    let blocks: [ExplainBlock]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                BlockView(block: b)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct BlockView: View {
    let block: ExplainBlock
    var body: some View {
        switch block {
        case .note(let text):
            NoteBlock(text: text)
        case .verdict(let tone, let text):
            VerdictBlock(tone: tone, text: text)
        case .compare(let options):
            CompareBlock(options: options)
        case .steps(let steps):
            StepsBlock(steps: steps)
        case .checklist(let items):
            ChecklistBlock(items: items)
        case .diff(let file, let lines):
            DiffBlock(file: file, lines: lines)
        case .fact(let label, let value, let source):
            FactBlock(label: label, value: value, source: source)
        case .sources(let checked, let assumed):
            SourcesBlock(checked: checked, assumed: assumed)
        }
    }
}

private struct NoteBlock: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 15)).lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: 680, alignment: .leading)
    }
}

private struct VerdictBlock: View {
    let tone: Tone
    let text: String
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: tone.symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tone.color)
                .accessibilityLabel(tone.word)
            Text(text)
                .font(.system(size: 15, weight: .medium)).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background {
            ZStack(alignment: .leading) {
                shape.fill(Ink.other)
                shape.fill(tone.color.opacity(contrast == .increased ? 0.24 : 0.14))
                Rectangle().fill(tone.color).frame(width: 4)
            }
            .clipShape(shape)
        }
        .overlay { shape.strokeBorder(contrast == .increased ? tone.color : Ink.border(contrast), lineWidth: 1).allowsHitTesting(false) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(tone.word): \(text)")
    }
}

private struct CompareBlock: View {
    let options: [OptionCompare]
    var body: some View {
        if options.count == 2 {
            HStack(alignment: .top, spacing: 10) {
                OptionCard(option: options[0]).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                OptionCard(option: options[1]).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(options.enumerated()), id: \.offset) { _, o in
                    OptionCard(option: o).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

private struct OptionCard: View {
    let option: OptionCompare
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        VStack(alignment: .leading, spacing: 8) {
            if option.recommended { RecommendedLabel() }
            Text(option.name).font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "arrow.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.soft).accessibilityLabel("Leads to")
                Text(option.leadsTo).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(option.good.enumerated()), id: \.offset) { _, g in
                ProsLine(text: g, good: true)
            }
            ForEach(Array(option.bad.enumerated()), id: \.offset) { _, b in
                ProsLine(text: b, good: false)
            }
            Spacer(minLength: 0)
        }
        .textSelection(.enabled)
        .padding(14)
        .background(Ink.other, in: shape)
        .overlay {
            shape.strokeBorder(option.recommended ? Color.cherry : Ink.border(contrast), lineWidth: 2).allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct RecommendedLabel: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "star.fill").font(.system(size: 10, weight: .bold)).accessibilityHidden(true)
            Text("Recommended").font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Color.cherry, in: .capsule)
    }
}

private struct ProsLine: View {
    let text: String
    let good: Bool
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: good ? "plus.circle.fill" : "minus.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(good ? Ink.good : Ink.bad)
                .accessibilityLabel(good ? "For" : "Against")
            Text(text).font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct StepsBlock: View {
    let steps: [Step]
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                StepRow(step: s, last: i == steps.count - 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct StepRow: View {
    let step: Step
    let last: Bool
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        Text(step.text)
            .font(.system(size: 14, weight: step.state == .now ? .semibold : .regular))
            .foregroundStyle(step.state == .next ? Color.soft : Color.primary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.leading, 30)
            .padding(.bottom, last ? 0 : 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .topLeading) { rail }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(step.state.word): \(step.text)")
    }

    /// The dot, and the line down to the next one.
    private var rail: some View {
        VStack(spacing: 2) {
            Image(systemName: step.state.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(step.state.color)
                .frame(width: 20, height: 18)
            if !last {
                Rectangle().fill(Color.white.opacity(contrast == .increased ? 0.5 : 0.22)).frame(width: 2)
            }
        }
        .frame(width: 20)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityHidden(true)
    }
}

private struct ChecklistBlock: View {
    let items: [Check]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, c in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: c.state.symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(c.state.color)
                        .frame(width: 18)
                    Text(c.text).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(c.state.word): \(c.text)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DiffBlock: View {
    let file: String
    let lines: [DiffLine]
    @Environment(\.colorSchemeContrast) private var contrast
    /// The block's visible width, so short lines' tints still reach its right edge.
    @State private var width: CGFloat = 0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text").font(.system(size: 11)).accessibilityHidden(true)
                Text(file).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.head).textSelection(.enabled)
            }
            .foregroundStyle(Color.soft)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Changes in \(file)")
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                        DiffRow(line: l, minWidth: width)
                    }
                }
                .padding(.vertical, 6)
                .frame(minWidth: width, alignment: .leading)
                .textSelection(.enabled)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in proxy.size.width } action: { w in width = w }
            .scrollIndicators(.automatic)
            .background(Ink.code, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Ink.border(contrast), lineWidth: 1).allowsHitTesting(false) }
        }
    }
}

private struct DiffRow: View {
    let line: DiffLine

    private var mark: String {
        switch line.kind {
        case .add: "+"
        case .remove: "-"
        case .context: " "
        }
    }
    private var fill: Color {
        switch line.kind {
        case .add: Ink.added
        case .remove: Ink.removed
        case .context: Color.clear
        }
    }
    private var word: String {
        switch line.kind {
        case .add: "Added"
        case .remove: "Removed"
        case .context: "Unchanged"
        }
    }

    var minWidth: CGFloat = 0

    var body: some View {
        HStack(spacing: 0) {
            Text(mark)
                .foregroundStyle(line.kind == .add ? Ink.good : line.kind == .remove ? Ink.bad : Color.soft)
                .frame(width: 22)
            Text(line.text.isEmpty ? " " : line.text)
                .fixedSize()
                .padding(.trailing, 14)
        }
        .font(.system(size: 12.5, design: .monospaced))
        .padding(.vertical, 1)
        .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .leading)
        .background(fill)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(word): \(line.text)")
    }
}

private struct FactBlock: View {
    let label: String
    let value: String
    let source: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.soft)
            Text(value).font(.system(size: 16, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "doc.text.magnifyingglass").font(.system(size: 10)).accessibilityHidden(true)
                Text(source).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(Color.soft)
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(value). Read in \(source)")
    }
}

private struct SourcesBlock: View {
    let checked: [String]
    let assumed: [String]
    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            if !checked.isEmpty {
                SourceList(title: "Checked", symbol: "checkmark", color: Ink.good, items: checked)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            if !assumed.isEmpty {
                SourceList(title: "Not checked", symbol: "questionmark", color: Color.soft, items: assumed)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }
}

private struct SourceList: View {
    let title: String
    let symbol: String
    let color: Color
    let items: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(color).accessibilityHidden(true)
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, s in
                Text(s).font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(items.joined(separator: ", "))")
    }
}

// MARK: Facts

/// The facts from the app's own data: project, feature, deliverable, how long it has waited, what it unblocks, the pull request.
struct FactsStrip: View {
    let facts: DecisionFacts
    @Environment(AppModel.self) private var model

    var body: some View {
        FlowLayout(spacing: 6) {
            Chip(symbol: nil, text: facts.project, strong: true)
                .accessibilityLabel("Project \(facts.project)")
            if let feature = facts.feature, !feature.isEmpty {
                TopicTag(project: facts.project, topic: feature)
                    .accessibilityLabel("Feature \(feature)")
            }
            if let deliverable = facts.deliverable, !deliverable.isEmpty {
                Chip(symbol: "shippingbox", text: deliverable, strong: false)
                    .accessibilityLabel("Deliverable \(deliverable)")
            }
            if let since = facts.waitingSince {
                Chip(symbol: "clock", text: "Waiting for \(age(since, model.now))", strong: false)
                    .accessibilityLabel("Waiting for \(spokenAge(since, model.now))")
            }
            if facts.frees > 0 {
                Chip(symbol: "arrow.triangle.branch", text: facts.frees == 1 ? "Unblocks 1 task" : "Unblocks \(facts.frees) tasks", strong: false)
            }
            if let pr = facts.pr {
                PRChip(url: pr)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Chip: View {
    let symbol: String?
    let text: String
    let strong: Bool
    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.soft).accessibilityHidden(true) }
            Text(text).font(.system(size: 12, weight: strong ? .semibold : .medium)).lineLimit(1)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Ink.other, in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }
}

private struct PRChip: View {
    let url: URL
    @Environment(AppModel.self) private var model

    private var number: String? {
        let last = url.lastPathComponent
        return Int(last) == nil ? nil : last
    }
    private var title: String { number.map { "PR #\($0)" } ?? "Pull request" }
    private var spoken: String { number.map { "Pull request \($0)" } ?? "Pull request" }

    var body: some View {
        Button { model.open(url) } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.pull").font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
                Text(title).font(.system(size: 12, weight: .medium)).underline()
                Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
            }
            .foregroundStyle(Color.cherryLight)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Ink.other, in: .rect(cornerRadius: 6))
        }
        .buttonStyle(PlainButton())
        .accessibilityLabel(spoken)
        .accessibilityHint("Opens it in the browser")
        .accessibilityAddTraits(.isLink)
        .help(url.absoluteString)
    }
}

/// "3 hours", for VoiceOver, where "3h" would be read badly.
private func spokenAge(_ since: Date, _ now: Date) -> String {
    let m = max(0, Int(now.timeIntervalSince(since) / 60))
    if m < 60 { return m == 1 ? "1 minute" : "\(m) minutes" }
    if m < 48 * 60 { let h = m / 60; return h == 1 ? "1 hour" : "\(h) hours" }
    let d = m / 1440
    return d == 1 ? "1 day" : "\(d) days"
}

// MARK: The top of a decision

/// The top of a decision: the brief when it is there, else the agent's question. `original` is the agent's own words, one click away.
struct BriefCard: View {
    let brief: DecisionBrief?
    let facts: DecisionFacts
    let original: String
    let speaker: Speaker
    var working = false
    /// The brief's reply text, shown when it could not be read as a brief.
    var fallback: String? = nil
    /// Why there is no brief, when writing it failed. Shown under the agent's words.
    var failed: String? = nil

    @State private var showOriginal = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FactsStrip(facts: facts)
            if let brief {
                explained(brief)
            } else {
                unexplained
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func explained(_ brief: DecisionBrief) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if !brief.context.isEmpty {
                Text(brief.context).font(.system(size: 13)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if !brief.problem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                BigTitle(text: brief.problem)
            } else if !firstLine.isEmpty {
                BigTitle(text: firstLine)
            }
            if !brief.ask.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "questionmark.circle.fill").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.cherryLight).accessibilityHidden(true)
                    Text(brief.ask).font(.system(size: 18, weight: .semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("The question: \(brief.ask)")
            }
            if !brief.blocks.isEmpty {
                ExplainBlocksView(blocks: brief.blocks).padding(.top, 2)
            }
            originalWords
        }
    }

    private var unexplained: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !firstLine.isEmpty { BigTitle(text: firstLine) }
            if !rest.isEmpty {
                Text(rest).font(.system(size: 15)).lineSpacing(3).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true).textSelection(.enabled).frame(maxWidth: 680, alignment: .leading)
            }
            if working {
                HStack(spacing: 10) {
                    Working()
                    Text("Explaining this for you\u{2026}").font(.system(size: 13)).foregroundStyle(Color.soft)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("The helper is explaining this for you")
            } else if let fallback, !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MessageRow(speaker: .helper, spoken: fallback) {
                    Text(fallback)
                }
            } else if let failed {
                Text(failed).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var originalWords: some View {
        DisclosureGroup(wordsTitle, isExpanded: $showOriginal) {
            Text(original)
                .font(.system(size: 14)).lineSpacing(3)
                .foregroundStyle(Color.soft)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
        }
        .font(.system(size: 13, weight: .medium))
        .animation(Motion.a(Motion.snap, still), value: showOriginal)
    }

    private var wordsTitle: String { speaker == .you ? "In your words" : "In the \(speaker.name.lowercased())\u{2019}s words" }

    private var lines: [Substring] { original.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) }
    private var firstLine: String { lines.first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "" }
    private var rest: String { lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The screen's big title, as the old question header had it.
private struct BigTitle: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 28, weight: .semibold)).tracking(-0.4)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityAddTraits(.isHeader)
    }
}
