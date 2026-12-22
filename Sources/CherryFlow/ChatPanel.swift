import CherryCore
import SwiftUI
import UniformTypeIdentifiers

// Step 12: trailing floating chat panel and its toolbar toggle.
// Holds no local view state: all conversation, draft and open state lives on AppModel so switching screens keeps the chat.

/// The toolbar button on every screen of the main window that toggles the chat panel (⌘⇧K).
struct ChatToolbarButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button(String(localized: "Chat", table: "Shell", bundle: .cherry), systemImage: "bubble.left.and.text.bubble.right") {
            model.chatOpen.toggle()
        }
        .labelStyle(.titleAndIcon)
        .keyboardShortcut("k", modifiers: [.command, .shift])
        .disabled(model.featureOpen || model.addingProject)
        .help(String(localized: "Chat with an agent about what is on screen (⇧⌘K)", table: "Shell", bundle: .cherry))
        .accessibilityValue(model.chatOpen ? String(localized: "Open", table: "Shell", bundle: .cherry) : String(localized: "Closed", table: "Shell", bundle: .cherry))
    }
}

/// Trailing panel floating over the current screen. Shows turns, answers via ExplainBlocksView,
/// proposals with exact before/after diffs and Apply, New chat, and any session problem.
struct ChatPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var importingFiles = false
    @State private var droppingFiles = false
    @State private var draftSelection: TextSelection?
    @State private var fieldHeight: Double = chatComposerMinHeight
    // CF-505: start at the newest messages on open, reopen, or once messages finish loading.
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var scrollTracker = ChatScrollTracker()
    @State private var latestScrollViewport: ChatScrollViewport?
    @State private var scrollPinToken = 0
    @State private var scrollSettleTask: Task<Void, Never>?

    private var isChatPresented: Bool {
        model.chatOpen && !model.featureOpen && !model.addingProject
    }

    private var scrollSnapshot: ChatScrollSnapshot {
        model.chat.scrollSnapshot(isPresented: isChatPresented)
    }

    private var draftBinding: Binding<String> {
        Binding(get: { model.chatDraft }, set: { model.chatDraft = $0 })
    }

    private var trimmedDraft: String {
        model.chatDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSend: Bool {
        (!trimmedDraft.isEmpty || !model.chatAttachments.isEmpty) && !model.chat.working
    }

    private var canStartNewChat: Bool {
        !model.chat.turns.isEmpty
            || model.chat.working
            || model.chat.problem != nil
            || model.chat.id != nil
            || !model.chatDraft.isEmpty
            || !model.chatAttachments.isEmpty
            || model.chatAttachmentProblem != nil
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

    /// CF-356: what the sound button does next.
    private var soundsLabel: String {
        model.chatSoundsMuted
            ? String(localized: "Turn chat sounds on", table: "Shell", bundle: .cherry)
            : String(localized: "Mute chat sounds", table: "Shell", bundle: .cherry)
    }

    /// CF-356: a new message slides up a little while it fades in; with Reduce Motion it only fades.
    private var entry: AnyTransition {
        switch chatEntryMotion(reduceMotion: still) {
        case .slide: .asymmetric(insertion: .offset(y: 14).combined(with: .opacity), removal: .opacity)
        case .fade: .opacity
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            divider
            conversation
            if let problem = model.chatAttachmentProblem, !problem.isEmpty {
                problemBanner(problem, dismiss: { model.clearChatAttachmentProblem() })
            }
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
        .dropDestination(for: URL.self) { urls, _ in
            droppingFiles = false
            guard !model.chat.working else { return }
            withAccess(urls) { model.attachChatFiles($0) }
        }
        .onDropSessionUpdated { session in
            switch session.phase {
            case .entering, .active: droppingFiles = !model.chat.working
            default: droppingFiles = false
            }
        }
        .dismissOnOutsideClick(
            id: "chat-panel",
            isPresented: { isChatPresented },
            kind: .overlay,
            zOrder: PanelLayer.chat
        ) {
            model.chatOpen = false
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Chat", table: "Shell", bundle: .cherry))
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
                Text(String(localized: "New chat", table: "Shell", bundle: .cherry))
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            .buttonStyle(SoftButton(radius: 8, base: 0.08))
            .disabled(!canStartNewChat)
            .opacity(canStartNewChat ? 1 : 0.45)
            .help(String(localized: "Clear this conversation and start over", table: "Shell", bundle: .cherry))

            Button {
                model.chatSoundsMuted.toggle()
            } label: {
                Image(systemName: model.chatSoundsMuted ? "speaker.slash" : "speaker.wave.2")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.soft)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(IconButton(size: 28))
            .accessibilityLabel(soundsLabel)
            .help(soundsLabel)

            Button {
                model.chatOpen = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.soft)
            }
            .buttonStyle(IconButton(size: 28))
            .accessibilityLabel(String(localized: "Close chat", table: "Shell", bundle: .cherry))
            .help(String(localized: "Close chat (⇧⌘K)", table: "Shell", bundle: .cherry))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var conversation: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if model.chat.turns.isEmpty && !model.chat.working {
                    emptyState
                }
                ForEach(model.chat.turns) { turn in
                    ChatTurnView(turn: turn, entry: entry)
                        .id(turn.id)
                        .transition(entry)
                }
                if model.chat.working {
                    HStack(spacing: 10) {
                        ThinkingDots()
                        Text(String(localized: "Thinking\u{2026}", table: "Shell", bundle: .cherry))
                            .font(.system(size: 13))
                            .foregroundStyle(Color.soft)
                    }
                    .padding(.horizontal, 4)
                    .id("chat-working")
                    .transition(entry)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(String(localized: "The agent is thinking", table: "Shell", bundle: .cherry))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            // CF-356: questions, answers and the thinking row come in with the app's spring (a fade with Reduce Motion).
            .animation(Motion.a(.cherrySpring, still), value: model.chat.turnMarks)
            .animation(Motion.a(.cherrySpring, still), value: model.chat.working)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .scrollPosition($scrollPosition)
        .onAppear {
            handleScroll(scrollTracker.appear(scrollSnapshot))
        }
        .onDisappear {
            scrollSettleTask?.cancel()
            scrollSettleTask = nil
        }
        .onChange(of: scrollSnapshot) { _, newSnapshot in
            handleScroll(scrollTracker.update(newSnapshot, reduceMotion: still))
        }
        .onScrollGeometryChange(for: ChatScrollViewport.self) { geometry in
            let maxOffsetY = max(
                -geometry.contentInsets.top,
                geometry.contentSize.height + geometry.contentInsets.bottom - geometry.containerSize.height
            )
            let gap = max(0, maxOffsetY - geometry.contentOffset.y)
            return ChatScrollViewport(
                containerHeight: Double(geometry.containerSize.height.rounded()),
                contentHeight: Double(geometry.contentSize.height.rounded()),
                maxOffsetY: Double(maxOffsetY.rounded(.up)),
                distanceFromBottom: gap <= 0.5 ? 0 : Double(gap.rounded(.up))
            )
        } action: { _, viewport in
            latestScrollViewport = viewport
            handleScroll(scrollTracker.viewportChanged(viewport, reduceMotion: still))
        }
        .onScrollPhaseChange { _, newPhase in
            if newPhase == .interacting || newPhase == .tracking {
                scrollTracker.userDidScroll()
                scrollSettleTask?.cancel()
                scrollSettleTask = nil
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleScroll(_ action: ChatScrollAction) {
        guard action != .none else {
            if !scrollTracker.isPinningToBottom {
                scrollSettleTask?.cancel()
                scrollSettleTask = nil
            }
            return
        }
        scrollPinToken += 1
        let token = scrollPinToken
        applyScroll(action)
        scrollSettleTask?.cancel()
        scrollSettleTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, scrollTracker.isPinningToBottom, token == scrollPinToken else { return }
            if latestScrollViewport?.isAtBottom != true {
                applyScroll(action)
            }
            // Wait past RootView's Motion.morph return spring so deferred layout and scrollbar widths settle.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, scrollTracker.isPinningToBottom, token == scrollPinToken else { return }
            if action == .jumpToBottom, latestScrollViewport?.isAtBottom != true {
                applyScroll(.jumpToBottom)
            }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, token == scrollPinToken else { return }
            if scrollTracker.isPinningToBottom, latestScrollViewport?.isAtBottom != true {
                applyScroll(.jumpToBottom)
            }
            scrollTracker.finishPinning()
        }
    }

    private func applyScroll(_ action: ChatScrollAction) {
        switch action {
        case .none:
            break
        case .jumpToBottom:
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scrollToBottom()
            }
        case .animateToBottom:
            withAnimation(.cherrySpring) {
                scrollToBottom()
            }
        }
    }

    private func scrollToBottom() {
        // Prefer an explicit y offset once measured so repeated pin passes after layout growth
        // still move the scroll view even when `scrollPosition` already holds `edge: .bottom`.
        if let viewport = latestScrollViewport, viewport.overflows {
            let targetY = CGFloat(viewport.maxOffsetY)
            if scrollPosition.point?.y != targetY {
                scrollPosition.scrollTo(y: targetY)
            } else {
                scrollPosition.scrollTo(edge: .bottom)
            }
        } else {
            scrollPosition.scrollTo(edge: .bottom)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Color.soft)
                .accessibilityHidden(true)
            Text(String(localized: "Ask about what is on screen", table: "Shell", bundle: .cherry))
                .font(.system(size: 15, weight: .semibold))
            Text(String(localized: "The agent reads this project\u{2019}s cards, comments, vault and code. Nothing changes until you press Apply.", table: "Shell", bundle: .cherry))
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

    private func problemBanner(_ text: String, dismiss: (() -> Void)? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.amber)
                .accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                problemBannerText(text)
                ScrollView {
                    problemBannerText(text)
                }
            }
            .frame(maxHeight: 120)
            Spacer(minLength: 0)
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.amber)
                }
                .buttonStyle(IconButton(size: 22))
                .accessibilityLabel(String(localized: "Close", table: "Common", bundle: .cherry))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.amber.opacity(0.12))
        .overlay(alignment: .top) { divider }
        .accessibilityElement(children: dismiss == nil ? .combine : .contain)
        .accessibilityLabel(String(localized: "Problem: \(text)", table: "Shell", bundle: .cherry))
    }

    private func problemBannerText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Color.amber)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.chatAttachments.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(model.chatAttachments) { attachment in
                        ChatAttachmentChip(attachment: attachment) {
                            model.removeChatAttachment(attachment.id)
                        }
                    }
                }
            }
            if droppingFiles {
                HStack(spacing: 6) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(String(localized: "Drop files to attach", table: "Shell", bundle: .cherry))
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(Color.cherryLight)
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    importingFiles = true
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(model.chatAttachments.isEmpty ? Color.soft : Color.white)
                }
                .buttonStyle(IconButton(size: 36))
                .disabled(model.chat.working)
                .opacity(model.chat.working ? 0.45 : 1)
                .help(String(
                    localized: "Attach files (up to \(Int64(ChatAttachmentLimits.maxFilesPerMessage)) files, \(fileSize(ChatAttachmentLimits.maxFileBytes)) each)",
                    table: "Shell",
                    bundle: .cherry
                ))
                .accessibilityLabel(String(localized: "Attach files", table: "Shell", bundle: .cherry))
                .fileImporter(isPresented: $importingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                    if case .success(let urls) = result {
                        withAccess(urls) { model.attachChatFiles($0) }
                    }
                }

                // CF-360: grows up to eight lines, then scrolls inside (scroll wheel and keyboard); a capsule while it holds one line.
                // A hidden label sizes the field; the editor on top of it scrolls when the draft is longer than eight lines.
                Text(verbatim: chatComposerSizingText(model.chatDraft))
                    .lineLimit(chatComposerLineLimit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, editorLinePadding)
                    .hidden()
                    .accessibilityHidden(true)
                    .overlay(alignment: .topLeading) {
                        if model.chatDraft.isEmpty {
                            Text(composerPrompt)
                                .foregroundStyle(Color.soft)
                                .lineLimit(1)
                                .padding(.horizontal, editorLinePadding)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .overlay {
                        TextEditor(text: draftBinding, selection: $draftSelection)
                            .scrollContentBackground(.hidden)
                            // No scroller, so the editor wraps at the same width as the sizing label; the wheel still scrolls.
                            .scrollIndicators(.never)
                            .accessibilityLabel(composerPrompt)
                            // Return and the keypad Enter (U+0003) behave alike.
                            .onKeyPress(keys: [.return, KeyEquivalent("\u{3}")], phases: .down) { press in
                                switch chatReturnKeyAction(
                                    shift: press.modifiers.contains(.shift),
                                    option: press.modifiers.contains(.option),
                                    command: press.modifiers.contains(.command),
                                    control: press.modifiers.contains(.control)
                                ) {
                                case .send:
                                    send()
                                    return .handled
                                case .newline:
                                    insertNewline()
                                    return .handled
                                case .ignore:
                                    return .ignored
                                }
                            }
                    }
                .font(.system(size: 13.5))
                .padding(.horizontal, 14 - editorLinePadding)
                .padding(.vertical, 8)
                .frame(minHeight: chatComposerMinHeight)
                .onGeometryChange(for: Double.self) { Double($0.size.height) } action: { fieldHeight = $0 }
                .background(Color.black.opacity(0.45), in: .rect(cornerRadius: fieldCornerRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: fieldCornerRadius)
                        .strokeBorder(
                            droppingFiles
                                ? Color.cherryLight
                                : Color.white.opacity(contrast == .increased ? 0.55 : 0.24),
                            lineWidth: droppingFiles ? 1.5 : 1
                        )
                }
                .dropDestination(for: URL.self) { urls, _ in
                    droppingFiles = false
                    guard !model.chat.working else { return }
                    withAccess(urls) { model.attachChatFiles($0) }
                }

                Button(action: send) {
                    Text(String(localized: "Send", table: "Shell", bundle: .cherry))
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                }
                .buttonStyle(SolidCherry())
                .disabled(!canSend)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(droppingFiles ? Color.cherry.opacity(0.12) : Color.clear)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(contrast == .increased ? 0.3 : 0.10))
            .frame(height: 1)
    }

    /// The text editor's own padding at each line's start and end; the hidden sizing label copies it so both wrap alike.
    private let editorLinePadding: CGFloat = 5

    private var composerPrompt: String {
        model.chat.turns.isEmpty
            ? String(localized: "Ask about this screen\u{2026}", table: "Shell", bundle: .cherry)
            : String(localized: "Ask a follow-up\u{2026}", table: "Shell", bundle: .cherry)
    }

    private var fieldCornerRadius: Double { chatComposerCornerRadius(height: fieldHeight) }

    /// CF-360: Shift+Return puts a line break where the cursor is, or in place of the selected text.
    private func insertNewline() {
        let text = model.chatDraft
        var range: Range<Int>?
        if case .selection(let selected)? = draftSelection?.indices,
           selected.lowerBound <= text.endIndex, selected.upperBound <= text.endIndex {
            range = selected.lowerBound.utf16Offset(in: text)..<selected.upperBound.utf16Offset(in: text)
        }
        let edit = chatInsertingNewline(into: text, utf16Range: range)
        model.chatDraft = edit.text
        let cursor = String.Index(utf16Offset: edit.cursor, in: edit.text)
        draftSelection = TextSelection(insertionPoint: cursor)
    }

    private func send() {
        guard canSend else { return }
        let text = trimmedDraft
        Task { await model.askChat(text) }
    }
}

// MARK: Turns

/// CF-356: three dots that rise and brighten in turn while the agent answers. With Reduce Motion they only fade;
/// in an inactive window they hold still.
private struct ThinkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.appearsActive) private var active

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { i in
                    let wave = (sin(t * 2 * .pi / 1.2 - Double(i) * 0.8) + 1) / 2
                    Circle()
                        .fill(Color.cherryLight)
                        .frame(width: 6, height: 6)
                        .opacity(0.3 + 0.7 * wave)
                        .offset(y: still ? 0 : -3 * wave)
                }
            }
        }
        .frame(width: 26, height: 18)
        .accessibilityHidden(true)
    }
}

private struct ChatTurnView: View {
    let turn: ChatTurn
    let entry: AnyTransition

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

    private var spokenQuestion: String {
        var parts: [String] = []
        if !turn.question.isEmpty { parts.append(turn.question) }
        if !turn.attachments.isEmpty {
            let names = turn.attachments.map(\.name).joined(separator: ", ")
            parts.append(String(localized: "Attached: \(names)", table: "Shell", bundle: .cherry))
        }
        return parts.joined(separator: ". ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MessageRow(speaker: .you, detail: turn.context.screen, spoken: spokenQuestion) {
                VStack(alignment: .leading, spacing: 8) {
                    if !turn.question.isEmpty {
                        Text(turn.question)
                            .foregroundStyle(.white)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !turn.attachments.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(turn.attachments) { attachment in
                                ChatAttachmentChip(attachment: attachment, remove: nil)
                            }
                        }
                    }
                }
            }
            if let problem = turn.problem, !problem.isEmpty {
                // CF-272: a reply that reported a problem is a failed turn, not an ordinary answer; its question is back in the field.
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .accessibilityHidden(true)
                    Text(String(localized: "Not fully answered: \(problem)", table: "Shell", bundle: .cherry))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12.5))
                .foregroundStyle(Color.amber)
                .accessibilityElement(children: .combine)
            }
            if !answerBlocks.isEmpty {
                MessageRow(speaker: .helper, detail: turn.backupProvider, spoken: spokenAnswer) {
                    ExplainBlocksView(blocks: answerBlocks)
                }
                .transition(entry)
            }
            ForEach(turn.proposals) { item in
                ChatProposalBox(item: item)
                    .transition(entry)
            }
        }
    }
}

/// One attached file chip: filename, size, and an optional remove button before sending.
private struct ChatAttachmentChip: View {
    let attachment: ChatAttachment
    let remove: (() -> Void)?

    private var iconName: String {
        let ext = (attachment.name as NSString).pathExtension
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .image) { return "photo" }
            if type.conforms(to: .pdf) || type.conforms(to: .text) { return "doc.text" }
        }
        return "doc"
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: iconName)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.soft)
                .accessibilityHidden(true)
            Text(attachment.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 190, alignment: .leading)
                .help(attachment.name)
            Text(fileSize(attachment.bytes))
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(Color.soft)
                .fixedSize()
            if let remove {
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Color.soft)
                }
                .buttonStyle(IconButton(size: 20))
                .help(String(localized: "Remove \(attachment.name)", table: "Shell", bundle: .cherry))
                .accessibilityLabel(String(localized: "Remove \(attachment.name)", table: "Shell", bundle: .cherry))
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, remove == nil ? 9 : 3)
        .padding(.vertical, 3)
        .background(Color.white.opacity(0.09), in: .capsule)
        .accessibilityElement(children: remove == nil ? .combine : .contain)
    }
}

// MARK: Proposals

private struct ChatProposalBox: View {
    let item: ChatProposalItem
    @Environment(AppModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var confirmingModelChange = false
    /// CF-390: bumped once when Applied arrives, to pulse the check.
    @State private var pulse = 0
    /// The pulse waiting for the Applied label to come in; cancelled if Reduce Motion turns on first.
    @State private var pendingPulse: Task<Void, Never>?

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
            let trimmed = proposal.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? String(localized: "Title missing", table: "Shell", bundle: .cherry) : trimmed
        }
        if let title = displayed.snapshot?.title, !title.isEmpty {
            return title
        }
        if let id = cardID, let task = model.task(id) {
            return task.title
        }
        return proposal.title ?? cardID ?? String(localized: "Card missing", table: "Shell", bundle: .cherry)
    }

    private var isApplying: Bool {
        item.state == .applying || model.chatApplying.contains(item.id)
    }

    private var phase: ChatApplyPhase { chatApplyPhase(state: item.state, applying: isApplying) }

    /// A fade with a slight scale; with Reduce Motion only the fade.
    private var phaseTransition: AnyTransition {
        switch chatApplyMotion(reduceMotion: still) {
        case .fadeAndScale: .opacity.combined(with: .scale(scale: 0.9, anchor: .trailing))
        case .fade: .opacity
        }
    }

    private var kindLabel: String {
        switch proposal.kind {
        case .editTitle: String(localized: "Edits the title", table: "Shell", bundle: .cherry)
        case .editText: String(localized: "Edits the card text", table: "Shell", bundle: .cherry)
        case .comment: String(localized: "Comments as you", table: "Shell", bundle: .cherry)
        case .move:
            if proposal.list == .building {
                String(localized: "Starts the task", table: "Shell", bundle: .cherry)
            } else {
                String(localized: "Moves the card", table: "Shell", bundle: .cherry)
            }
        case .create:
            if let list = proposal.list {
                String(localized: "Creates a card in \(list.rawValue)", table: "Shell", bundle: .cherry)
            } else {
                String(localized: "Creates a card", table: "Shell", bundle: .cherry)
            }
        case .answerDecision: String(localized: "Answers the decision as you", table: "Shell", bundle: .cherry)
        case .changeModel: String(localized: "Changes the builder model", table: "Shell", bundle: .cherry)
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
        case .changeModel: "arrow.triangle.2.circlepath"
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
            if let metadata = chatCreateMetadata(for: proposal) {
                ChatCreateMetadataSummary(metadata: metadata)
            }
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
                    Text(String(localized: "New card", table: "Shell", bundle: .cherry))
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
                         ? String(localized: "Changed since. Here is the new before and after.", table: "Shell", bundle: .cherry)
                         : String(localized: "Changed since. This proposal can no longer be applied.", table: "Shell", bundle: .cherry))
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
            reasonCallout(title: String(localized: "Refused", table: "Shell", bundle: .cherry), reason: reason, symbol: "xmark.octagon.fill", color: ChatInk.bad)
        case .failed(let reason):
            reasonCallout(title: String(localized: "Not applied", table: "Shell", bundle: .cherry), reason: reason, symbol: "exclamationmark.triangle.fill", color: ChatInk.warn)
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
            // CF-390: Apply, Applying… and Applied swap in one fixed-height slot, so the footer keeps its height.
            ZStack(alignment: .trailing) {
                switch phase {
                case .applying:
                    HStack(spacing: 6) {
                        Working()
                        Text(String(localized: "Applying\u{2026}", table: "Shell", bundle: .cherry))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.soft)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(String(localized: "Applying", table: "Shell", bundle: .cherry))
                    .transition(phaseTransition)
                case .applied:
                    Label {
                        Text(String(localized: "Applied", table: "Shell", bundle: .cherry))
                    } icon: {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolEffect(.bounce, options: .nonRepeating, value: pulse)
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(ChatInk.good)
                    .transition(phaseTransition)
                case .button:
                    Button {
                        if proposal.kind == .changeModel {
                            confirmingModelChange = true
                        } else {
                            model.applyChat(item.id)
                        }
                    } label: {
                        Text(String(localized: "Apply", table: "Shell", bundle: .cherry))
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(SolidCherry())
                    .disabled(item.state != .ready)
                    .transition(phaseTransition)
                }
            }
            .frame(minHeight: 30)
            .animation(Motion.a(.cherrySpring, still), value: phase)
        }
        .confirmationDialog(
            String(localized: "Change the builder model?", table: "Shell", bundle: .cherry),
            isPresented: $confirmingModelChange, titleVisibility: .visible
        ) {
            Button(String(localized: "Apply", table: "Shell", bundle: .cherry)) {
                model.applyChat(item.id, confirmedModelChange: true)
            }
            Button(String(localized: "Cancel", table: "Common", bundle: .cherry), role: .cancel) {}
        } message: {
            if let before = proposal.before, let after = proposal.model {
                Text("The next builder run will use \(after) in place of \(before).", tableName: "Shell", bundle: .cherry)
            }
        }
        .onChange(of: phase) { old, new in
            pendingPulse?.cancel()
            pendingPulse = nil
            guard chatApplyPulses(from: old, to: new, reduceMotion: still) else { return }
            // Bump after the Applied label is in, so its symbol effect sees the change.
            pendingPulse = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                pulse += 1
            }
        }
        // Reduce Motion turned on during the wait drops the pulse, so the check never moves (AC3).
        .onChange(of: still) { _, now in
            if now {
                pendingPulse?.cancel()
                pendingPulse = nil
            }
        }
        .onDisappear {
            pendingPulse?.cancel()
            pendingPulse = nil
        }
        .padding(.top, 2)
    }
}

/// Shows the repository and dependencies identified on a `create` proposal so the user can review them before Apply.
private struct ChatCreateMetadataSummary: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    let metadata: ChatCreateMetadata

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        VStack(alignment: .leading, spacing: 6) {
            if let repo = metadata.repo {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Repository", tableName: "Shell", bundle: .cherry)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.soft)
                    Text(verbatim: repo)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 5))
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }

            switch metadata.dependencies {
            case .none:
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Dependencies", tableName: "Shell", bundle: .cherry)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.soft)
                    Text("None", tableName: "Shell", bundle: .cherry)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.soft)
                }
                .accessibilityElement(children: .combine)
            case .cards(let ids):
                VStack(alignment: .leading, spacing: 4) {
                    Text("Dependencies", tableName: "Shell", bundle: .cherry)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.soft)
                    FlowLayout(spacing: 6) {
                        ForEach(ids, id: \.self) { dep in
                            dependencyBadge(for: dep)
                        }
                    }
                }
            case .missing:
                EmptyView()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: shape)
        .overlay {
            shape.strokeBorder(ChatInk.border(contrast), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func dependencyBadge(for dep: String) -> some View {
        let task = model.snapshot.tasks.first { $0.id == dep || (!$0.shortLink.isEmpty && $0.shortLink == dep) }
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(verbatim: dep)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.primary)
            if let title = task?.title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.soft)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 5))
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
    }
}

// MARK: Before / After Diff

/// One row of a proposal diff: `text` is strictly the card text, while `ending` carries any explicit
/// line-ending label (`"CRLF"`, `"CR"`, `"LF"`) rendered separately as a muted trailing badge.
private struct ChatDiffLine: Equatable {
    enum Kind: Equatable {
        case add, remove, context
    }

    var kind: Kind
    var text: String
    var ending: String? = nil
}

/// Renders a proposal's exact before and after in the visual style of `DiffBlock` (`ExplainViews.swift`),
/// with solid +/- gutter lines and no local view state.
private struct ChatProposalDiff: View {
    let checked: CheckedProposal
    @Environment(\.colorSchemeContrast) private var contrast

    private var proposal: ChatProposal { checked.proposal }

    private var heading: String {
        switch proposal.kind {
        case .editTitle: String(localized: "Title", table: "Shell", bundle: .cherry)
        case .editText: String(localized: "Card text", table: "Shell", bundle: .cherry)
        case .comment: String(localized: "Comment (as you)", table: "Shell", bundle: .cherry)
        case .move: String(localized: "List", table: "Shell", bundle: .cherry)
        case .create:
            if let list = proposal.list {
                String(localized: "New card in \(list.rawValue)", table: "Shell", bundle: .cherry)
            } else {
                String(localized: "New card", table: "Shell", bundle: .cherry)
            }
        case .answerDecision: String(localized: "Decision answer (as you)", table: "Shell", bundle: .cherry)
        case .changeModel: String(localized: "Builder model", table: "Shell", bundle: .cherry)
        }
    }

    /// Matches `ChatProposals.swift` precedence: `proposal.list` first, otherwise non-empty trimmed `proposal.after`.
    private var moveDestination: String? {
        if let list = proposal.list {
            return list.rawValue
        }
        if let trimmed = proposal.after?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        return nil
    }

    private var missingFields: [String] {
        switch proposal.kind {
        case .editTitle:
            let after = (proposal.after ?? proposal.title)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return after.isEmpty ? ["new title"] : []
        case .editText:
            return proposal.after == nil ? ["replacement text"] : []
        case .comment:
            let after = proposal.after?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return after.isEmpty ? ["comment text"] : []
        case .move:
            return moveDestination == nil ? ["destination list"] : []
        case .create:
            var missing: [String] = []
            if proposal.list == nil { missing.append("destination list") }
            if (proposal.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty {
                missing.append("title")
            }
            return missing
        case .changeModel:
            return proposal.model == nil ? ["builder model"] : []
        case .answerDecision:
            let after = proposal.after?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return after.isEmpty ? ["answer"] : []
        }
    }

    private var lines: [ChatDiffLine] {
        switch proposal.kind {
        case .editTitle:
            var out: [ChatDiffLine] = []
            let before = proposal.before ?? checked.snapshot?.title
            let after = proposal.after ?? proposal.title
            if let before, !before.isEmpty {
                out.append(ChatDiffLine(kind: after != nil ? .remove : .context, text: before))
            }
            if let after, !after.isEmpty {
                out.append(ChatDiffLine(kind: .add, text: after))
            }
            return out
        case .editText:
            let before = proposal.before ?? checked.snapshot?.desc
            let after = proposal.after
            switch (before, after) {
            case (let before?, let after?):
                return lineDiff(before: before, after: after)
            case (let before?, nil):
                // No replacement text was provided: show current text as unchanged context, never as a deletion.
                return splitDisplayLines(before, kind: .context)
            case (nil, let after?):
                return splitDisplayLines(after, kind: .add)
            case (nil, nil):
                return []
            }
        case .comment:
            guard let after = proposal.after, !after.isEmpty else { return [] }
            return splitDisplayLines(after, kind: .add)
        case .move:
            var out: [ChatDiffLine] = []
            let before = proposal.before ?? checked.snapshot?.list.rawValue
            let destination = moveDestination
            if let before, !before.isEmpty {
                out.append(ChatDiffLine(kind: destination != nil ? .remove : .context, text: before))
            }
            if let destination {
                out.append(ChatDiffLine(kind: .add, text: destination))
            }
            return out
        case .create:
            var out: [ChatDiffLine] = []
            if let title = proposal.title, !title.isEmpty {
                out.append(ChatDiffLine(kind: .add, text: title))
            }
            if let after = proposal.after, !after.isEmpty {
                let bodyLines = splitDisplayLines(after, kind: .add)
                if !bodyLines.isEmpty {
                    if !out.isEmpty {
                        out.append(ChatDiffLine(kind: .add, text: ""))
                    }
                    out.append(contentsOf: bodyLines)
                }
            }
            return out
        case .changeModel:
            var out: [ChatDiffLine] = []
            if let before = proposal.before { out.append(ChatDiffLine(kind: .remove, text: before)) }
            if let after = proposal.model { out.append(ChatDiffLine(kind: .add, text: after)) }
            return out
        case .answerDecision:
            var out: [ChatDiffLine] = []
            if let question = proposal.before, !question.isEmpty {
                out.append(contentsOf: splitDisplayLines(question, kind: .context))
            }
            if let answer = proposal.after, !answer.isEmpty {
                out.append(contentsOf: splitDisplayLines(answer, kind: .add))
            }
            return out
        }
    }

    @ViewBuilder
    var body: some View {
        if !lines.isEmpty || !missingFields.isEmpty {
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
            .accessibilityLabel(String(localized: "Before and after for \(heading)", table: "Shell", bundle: .cherry))

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    ChatDiffRow(line: line)
                }
                if !missingFields.isEmpty {
                    Text(String(localized: "Missing: \(missingFields.joined(separator: ", "))", table: "Shell", bundle: .cherry))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Color.soft)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .fixedSize(horizontal: false, vertical: true)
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
    let line: ChatDiffLine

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
        case .add: String(localized: "Added", table: "Shell", bundle: .cherry)
        case .remove: String(localized: "Removed", table: "Shell", bundle: .cherry)
        case .context: String(localized: "Unchanged", table: "Shell", bundle: .cherry)
        }
    }

    private var accessibilityText: String {
        if let ending = line.ending {
            return "\(word): \(line.text), line ending \(ending)"
        }
        return "\(word): \(line.text)"
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(mark)
                .foregroundStyle(line.kind == .add ? ChatInk.good : line.kind == .remove ? ChatInk.bad : Color.soft)
                .frame(width: 22)
            Text(line.text.isEmpty ? " " : line.text)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.trailing, line.ending == nil ? 12 : 6)
            Spacer(minLength: 0)
            if let ending = line.ending {
                Text(ending)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.soft)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 4))
                    .padding(.trailing, 8)
                    .textSelection(.disabled)
            }
        }
        .font(.system(size: 12.5, design: .monospaced))
        .padding(.vertical, 1.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill, in: Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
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

private struct RawLine: Equatable {
    var content: String
    var ending: String
}

/// Splits text into lines preserving exact line endings (`\r\n`, `\r`, `\n`, or none) so byte-level
/// line-ending edits are never hidden during comparison.
private func splitRawLines(_ text: String) -> [RawLine] {
    guard !text.isEmpty else { return [] }
    var lines: [RawLine] = []
    var current = String.UnicodeScalarView()
    let scalars = text.unicodeScalars
    var i = scalars.startIndex
    while i < scalars.endIndex {
        let s = scalars[i]
        if s == "\r" {
            let next = scalars.index(after: i)
            if next < scalars.endIndex && scalars[next] == "\n" {
                lines.append(RawLine(content: String(current), ending: "\r\n"))
                current = String.UnicodeScalarView()
                i = scalars.index(after: next)
            } else {
                lines.append(RawLine(content: String(current), ending: "\r"))
                current = String.UnicodeScalarView()
                i = next
            }
        } else if s == "\n" {
            lines.append(RawLine(content: String(current), ending: "\n"))
            current = String.UnicodeScalarView()
            i = scalars.index(after: i)
        } else {
            current.append(s)
            i = scalars.index(after: i)
        }
    }
    if !current.isEmpty {
        lines.append(RawLine(content: String(current), ending: ""))
    }
    return lines
}

private func endingLabel(_ ending: String) -> String? {
    switch ending {
    case "\r\n": "CRLF"
    case "\r": "CR"
    case "\n": "LF"
    default: nil
    }
}

private func splitLFLines(_ text: String) -> [String] {
    guard !text.isEmpty else { return [] }
    return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
}

private func splitDisplayLines(_ text: String, kind: ChatDiffLine.Kind) -> [ChatDiffLine] {
    guard !text.isEmpty else { return [] }
    if text.unicodeScalars.contains("\r") {
        return splitRawLines(text).map {
            ChatDiffLine(kind: kind, text: $0.content, ending: endingLabel($0.ending))
        }
    }
    return splitLFLines(text).map { ChatDiffLine(kind: kind, text: $0) }
}

private func lineDiff(before: String, after: String) -> [ChatDiffLine] {
    if before.unicodeScalars.contains("\r") || after.unicodeScalars.contains("\r") {
        let oldLines = splitRawLines(before)
        let newLines = splitRawLines(after)
        let diff = newLines.difference(from: oldLines)
        var removed = Set<Int>()
        var inserted: [Int: RawLine] = [:]
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, let element, _): inserted[offset] = element
            }
        }
        var result: [ChatDiffLine] = []
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < oldLines.count || newIndex < newLines.count {
            if oldIndex < oldLines.count, removed.contains(oldIndex) {
                let line = oldLines[oldIndex]
                result.append(ChatDiffLine(kind: .remove, text: line.content, ending: endingLabel(line.ending)))
                oldIndex += 1
            } else if let line = inserted[newIndex] {
                result.append(ChatDiffLine(kind: .add, text: line.content, ending: endingLabel(line.ending)))
                newIndex += 1
            } else if oldIndex < oldLines.count {
                let line = oldLines[oldIndex]
                result.append(ChatDiffLine(kind: .context, text: line.content))
                oldIndex += 1
                newIndex += 1
            } else {
                break
            }
        }
        return result
    }

    let oldLines = splitLFLines(before)
    let newLines = splitLFLines(after)
    let diff = newLines.difference(from: oldLines)
    var removed = Set<Int>()
    var inserted: [Int: String] = [:]
    for change in diff {
        switch change {
        case .remove(let offset, _, _): removed.insert(offset)
        case .insert(let offset, let element, _): inserted[offset] = element
        }
    }
    var result: [ChatDiffLine] = []
    var oldIndex = 0
    var newIndex = 0
    while oldIndex < oldLines.count || newIndex < newLines.count {
        if oldIndex < oldLines.count, removed.contains(oldIndex) {
            result.append(ChatDiffLine(kind: .remove, text: oldLines[oldIndex]))
            oldIndex += 1
        } else if let line = inserted[newIndex] {
            result.append(ChatDiffLine(kind: .add, text: line))
            newIndex += 1
        } else if oldIndex < oldLines.count {
            result.append(ChatDiffLine(kind: .context, text: oldLines[oldIndex]))
            oldIndex += 1
            newIndex += 1
        } else {
            break
        }
    }
    return result
}
