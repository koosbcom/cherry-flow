import CherryCore
import SwiftUI

// Step 12: trailing floating chat panel and its toolbar toggle.
// Holds no local view state: all conversation, draft and open state lives on AppModel so switching screens keeps the chat.

/// The toolbar button on every screen of the main window that toggles the chat panel (⌘⇧K).
struct ChatToolbarButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button("Chat", systemImage: "bubble.left.and.text.bubble.right") {
            model.chatOpen.toggle()
        }
        .labelStyle(.titleAndIcon)
        .keyboardShortcut("k", modifiers: [.command, .shift])
        .disabled(model.featureOpen || model.addingProject)
        .help("Chat with an agent about what is on screen (⇧⌘K)")
        .accessibilityValue(model.chatOpen ? "Open" : "Closed")
    }
}

/// Trailing panel floating over the current screen. Shows turns, answers via ExplainBlocksView,
/// proposals with exact before/after diffs and Apply, New chat, and any session problem.
struct ChatPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorSchemeContrast) private var contrast

    private var draftBinding: Binding<String> {
        Binding(get: { model.chatDraft }, set: { model.chatDraft = $0 })
    }

    private var trimmedDraft: String {
        model.chatDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canStartNewChat: Bool {
        !model.chat.turns.isEmpty
            || model.chat.working
            || model.chat.problem != nil
            || model.chat.id != nil
            || !model.chatDraft.isEmpty
    }

    private var contextLine: String {
        let shown = model.chatShown
        var parts = [shown.screen.rawValue]
        if let project = shown.project, !project.isEmpty {
            parts.append(project)
        }
        if let cardID = shown.card ?? shown.decision, let task = model.task(cardID) {
            parts.append(task.title)
        } else if let deliverableID = shown.deliverable,
                  let deliverable = model.deliverables.first(where: { $0.id == deliverableID }) {
            parts.append(deliverable.name)
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            divider
            conversation
            if let problem = model.chat.problem, !problem.isEmpty {
                problemBanner(problem)
            }
            divider
            composer
        }
        .clipShape(.rect(cornerRadius: 20))
        .frame(width: 460)
        .frame(maxHeight: .infinity)
        .background(Color.black.opacity(0.68), in: .rect(cornerRadius: 20))
        .pane(20)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Chat")
                    .font(.system(size: 16, weight: .semibold))
                Text(contextLine)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.soft)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Button {
                model.newChat()
            } label: {
                Text("New chat")
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            .buttonStyle(SoftButton(radius: 8, base: 0.08))
            .disabled(!canStartNewChat)
            .opacity(canStartNewChat ? 1 : 0.45)
            .help("Clear this conversation and start over")

            Button {
                model.chatOpen = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.soft)
            }
            .buttonStyle(IconButton(size: 28))
            .accessibilityLabel("Close chat")
            .help("Close chat (⇧⌘K)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if model.chat.turns.isEmpty && !model.chat.working {
                        emptyState
                    }
                    ForEach(model.chat.turns) { turn in
                        ChatTurnView(turn: turn)
                            .id(turn.id)
                    }
                    if model.chat.working {
                        HStack(spacing: 10) {
                            Working()
                            Text("Thinking\u{2026}")
                                .font(.system(size: 13))
                                .foregroundStyle(Color.soft)
                        }
                        .padding(.horizontal, 4)
                        .id("chat-working")
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("The agent is thinking")
                    }
                    Color.clear.frame(height: 1).id("chat-bottom")
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: model.chat.turns.count) { _, _ in scrollToBottom(proxy) }
            .onChange(of: model.chat.working) { _, _ in scrollToBottom(proxy) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        if still {
            proxy.scrollTo("chat-bottom", anchor: .bottom)
        } else {
            withAnimation(.cherrySpring) {
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Color.soft)
                .accessibilityHidden(true)
            Text("Ask about what is on screen")
                .font(.system(size: 15, weight: .semibold))
            Text("The agent reads this project\u{2019}s cards, comments, vault and code. Nothing changes until you press Apply.")
                .font(.system(size: 13))
                .foregroundStyle(Color.soft)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.panelRaised, in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(ChatInk.border(contrast), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func problemBanner(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.amber)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(Color.amber)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.amber.opacity(0.12))
        .overlay(alignment: .top) { divider }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Problem: \(text)")
    }

    private var composer: some View {
        HStack(spacing: 8) {
            TextField(
                model.chat.turns.isEmpty ? "Ask about this screen\u{2026}" : "Ask a follow-up\u{2026}",
                text: draftBinding
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(Color.black.opacity(0.45), in: .capsule)
            .overlay {
                Capsule()
                    .strokeBorder(Color.white.opacity(contrast == .increased ? 0.55 : 0.24), lineWidth: 1)
            }
            .onSubmit(send)

            Button(action: send) {
                Text("Send")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14)
                    .frame(height: 36)
            }
            .buttonStyle(SolidCherry())
            .disabled(trimmedDraft.isEmpty || model.chat.working)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(contrast == .increased ? 0.3 : 0.10))
            .frame(height: 1)
    }

    private func send() {
        let text = trimmedDraft
        guard !text.isEmpty, !model.chat.working else { return }
        Task { await model.askChat(text) }
    }
}

// MARK: Turns

private struct ChatTurnView: View {
    let turn: ChatTurn

    private var answerBlocks: [ExplainBlock] {
        var result: [ExplainBlock] = []
        if let answer = turn.answer?.trimmingCharacters(in: .whitespacesAndNewlines), !answer.isEmpty {
            result.append(.note(answer))
        }
        if let blocks = turn.blocks {
            result.append(contentsOf: blocks)
        }
        return result
    }

    private var spokenAnswer: String {
        answerBlocks.flatMap(\.texts).joined(separator: ". ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MessageRow(speaker: .you, detail: turn.context.screen, spoken: turn.question) {
                Text(turn.question)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !answerBlocks.isEmpty {
                MessageRow(speaker: .helper, spoken: spokenAnswer) {
                    ExplainBlocksView(blocks: answerBlocks)
                }
            }
            ForEach(turn.proposals) { item in
                ChatProposalBox(item: item)
            }
        }
    }
}

// MARK: Proposals

private struct ChatProposalBox: View {
    let item: ChatProposalItem
    @Environment(AppModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast

    private var displayed: CheckedProposal {
        if case .stale(_, let fresh) = item.state, let fresh {
            return fresh
        }
        return item.checked
    }

    private var proposal: ChatProposal { displayed.proposal }

    private var cardID: String? {
        proposal.card ?? displayed.snapshot?.card
    }

    private var cardTitle: String {
        if proposal.kind == .create {
            return proposal.title ?? "New card"
        }
        if let title = displayed.snapshot?.title, !title.isEmpty {
            return title
        }
        if let id = cardID, let task = model.task(id) {
            return task.title
        }
        return proposal.title ?? cardID ?? "Card"
    }

    private var kindLabel: String {
        switch proposal.kind {
        case .editTitle: "Edits the title"
        case .editText: "Edits the card text"
        case .comment: "Comments as you"
        case .move: "Moves the card"
        case .create:
            if let list = proposal.list {
                "Creates a card in \(list.rawValue)"
            } else {
                "Creates a card"
            }
        case .answerDecision: "Answers the decision as you"
        }
    }

    private var kindSymbol: String {
        switch proposal.kind {
        case .editTitle: "pencil"
        case .editText: "doc.text"
        case .comment: "text.bubble"
        case .move: "arrow.right.square"
        case .create: "plus.square"
        case .answerDecision: "checkmark.bubble"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        VStack(alignment: .leading, spacing: 10) {
            header
            if !proposal.why.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(proposal.why)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.soft)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            stateCallout
            ChatProposalDiff(checked: displayed)
            footer
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.panelRaised, in: shape)
        .overlay {
            shape.strokeBorder(ChatInk.border(contrast), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: kindSymbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.cherryLight)
                    .accessibilityHidden(true)
                Text(kindLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.cherryLight)
                Spacer(minLength: 6)
                if let cardID, !cardID.isEmpty {
                    Text(cardID)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.soft)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 5))
                        .textSelection(.enabled)
                } else if proposal.kind == .create {
                    Text("New card")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.soft)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 5))
                }
            }
            Text(cardTitle)
                .font(.system(size: 14, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var stateCallout: some View {
        switch item.state {
        case .stale(let reason, let fresh):
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ChatInk.warn)
                        .accessibilityHidden(true)
                    Text(fresh != nil
                         ? "Changed since. Here is the new before and after."
                         : "Changed since. This proposal can no longer be applied.")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(ChatInk.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !reason.isEmpty {
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.soft)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ChatInk.warn.opacity(0.12), in: .rect(cornerRadius: 10))
        case .refused(let reason):
            reasonCallout(title: "Refused", reason: reason, symbol: "xmark.octagon.fill", color: ChatInk.bad)
        case .failed(let reason):
            reasonCallout(title: "Not applied", reason: reason, symbol: "exclamationmark.triangle.fill", color: ChatInk.warn)
        case .ready, .applying, .applied:
            EmptyView()
        }
    }

    private func reasonCallout(title: String, reason: String, symbol: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(color)
            }
            if !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12), in: .rect(cornerRadius: 10))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let note = item.note, !note.isEmpty {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.soft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            switch item.state {
            case .applying:
                HStack(spacing: 6) {
                    Working()
                    Text("Applying\u{2026}")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.soft)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Applying")
            case .applied:
                Label("Applied", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(ChatInk.good)
            case .ready, .stale, .refused, .failed:
                Button {
                    model.applyChat(item.id)
                } label: {
                    Text("Apply")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                }
                .buttonStyle(SolidCherry())
                .disabled(item.state != .ready)
            }
        }
        .padding(.top, 2)
    }
}

// MARK: Before / After Diff

/// Renders a proposal's exact before and after in the visual style of `DiffBlock` (`ExplainViews.swift`),
/// with solid +/- gutter lines and no local view state.
private struct ChatProposalDiff: View {
    let checked: CheckedProposal
    @Environment(\.colorSchemeContrast) private var contrast

    private var proposal: ChatProposal { checked.proposal }

    private var heading: String {
        switch proposal.kind {
        case .editTitle: "Title"
        case .editText: "Card text"
        case .comment: "Comment (as you)"
        case .move: "List"
        case .create: "New card in \(proposal.list?.rawValue ?? "To Do")"
        case .answerDecision: "Decision answer (as you)"
        }
    }

    private var lines: [DiffLine] {
        switch proposal.kind {
        case .editTitle:
            var out: [DiffLine] = []
            if let before = proposal.before ?? checked.snapshot?.title, !before.isEmpty {
                out.append(DiffLine(.remove, before))
            }
            if let after = proposal.after ?? proposal.title, !after.isEmpty {
                out.append(DiffLine(.add, after))
            }
            return out
        case .editText:
            let before = proposal.before ?? checked.snapshot?.desc ?? ""
            let after = proposal.after ?? ""
            return lineDiff(before: before, after: after)
        case .comment:
            return splitLines(proposal.after ?? "").map { DiffLine(.add, $0) }
        case .move:
            var out: [DiffLine] = []
            if let before = proposal.before ?? checked.snapshot?.list.rawValue, !before.isEmpty {
                out.append(DiffLine(.remove, before))
            }
            if let after = proposal.after ?? proposal.list?.rawValue, !after.isEmpty {
                out.append(DiffLine(.add, after))
            }
            return out
        case .create:
            var out: [DiffLine] = []
            if let title = proposal.title, !title.isEmpty {
                out.append(DiffLine(.add, title))
            }
            let bodyLines = splitLines(proposal.after ?? "")
            if !bodyLines.isEmpty {
                if !out.isEmpty {
                    out.append(DiffLine(.add, ""))
                }
                out.append(contentsOf: bodyLines.map { DiffLine(.add, $0) })
            }
            return out
        case .answerDecision:
            var out: [DiffLine] = []
            if let question = proposal.before, !question.isEmpty {
                out.append(contentsOf: splitLines(question).map { DiffLine(.context, $0) })
            }
            if let answer = proposal.after, !answer.isEmpty {
                out.append(contentsOf: splitLines(answer).map { DiffLine(.add, $0) })
            }
            return out
        }
    }

    @ViewBuilder
    var body: some View {
        if !lines.isEmpty {
            diffBox
        }
    }

    private var diffBox: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .font(.system(size: 11))
                    .accessibilityHidden(true)
                Text(heading)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.soft)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Before and after for \(heading)")

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    ChatDiffRow(line: line)
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .background(ChatInk.code, in: shape)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(ChatInk.border(contrast), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct ChatDiffRow: View {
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
        case .add: ChatInk.added
        case .remove: ChatInk.removed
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

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(mark)
                .foregroundStyle(line.kind == .add ? ChatInk.good : line.kind == .remove ? ChatInk.bad : Color.soft)
                .frame(width: 22)
            Text(line.text.isEmpty ? " " : line.text)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.trailing, 12)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12.5, design: .monospaced))
        .padding(.vertical, 1.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill, in: Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(word): \(line.text)")
    }
}

// MARK: Helpers

/// Solid content-layer palette matching `ExplainViews.swift`.
private enum ChatInk {
    static let good = Color(red: 0.45, green: 0.86, blue: 0.52)
    static let bad = Color.cherryLight
    static let warn = Color.amber
    static let added = Color(red: 0.10, green: 0.24, blue: 0.13)
    static let removed = Color(red: 0.30, green: 0.08, blue: 0.11)
    static let code = Color(white: 0.05)

    static func border(_ contrast: ColorSchemeContrast) -> Color {
        Color.white.opacity(contrast == .increased ? 0.5 : 0.12)
    }
}

private func splitLines(_ text: String) -> [String] {
    guard !text.isEmpty else { return [] }
    return text
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .split(separator: "\n", omittingEmptySubsequences: false)
        .map(String.init)
}

private func lineDiff(before: String, after: String) -> [DiffLine] {
    let oldLines = splitLines(before)
    let newLines = splitLines(after)
    let diff = newLines.difference(from: oldLines)
    var removed = Set<Int>()
    var inserted: [Int: String] = [:]
    for change in diff {
        switch change {
        case .remove(let offset, _, _): removed.insert(offset)
        case .insert(let offset, let element, _): inserted[offset] = element
        }
    }
    var result: [DiffLine] = []
    var oldIndex = 0
    var newIndex = 0
    while oldIndex < oldLines.count || newIndex < newLines.count {
        if oldIndex < oldLines.count, removed.contains(oldIndex) {
            result.append(DiffLine(.remove, oldLines[oldIndex]))
            oldIndex += 1
        } else if let line = inserted[newIndex] {
            result.append(DiffLine(.add, line))
            newIndex += 1
        } else if oldIndex < oldLines.count {
            result.append(DiffLine(.context, oldLines[oldIndex]))
            oldIndex += 1
            newIndex += 1
        } else {
            break
        }
    }
    return result
}
