import SwiftUI
import CherryCore

struct AgentChatView: View {
    let context: AgentChatContext
    @State private var chat = AgentCardChat()
    @State private var answer = ""
    @State private var confirmingStop = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let deadline = chat.quotaDeadline {
                Label {
                    Text(verbatim: quotaWaitText(deadline))
                } icon: {
                    Image(systemName: "clock")
                }
                .foregroundStyle(Color.amber)
                .fontWeight(.medium)
            }
            if let session = chat.session {
                header(session)
                transcript
                if chat.controls.canAnswer, let pending = chat.pending {
                    composer(pending)
                }
                if chat.connectionFailed {
                    Text("Connection lost. Reconnecting…", tableName: "AgentChat", bundle: .cherry)
                        .foregroundStyle(Color.amber)
                }
                if let failedCommand = chat.failedCommand {
                    commandError(failedCommand)
                }
            }
        }
        .task(id: context) { await chat.follow(context) }
        .onChange(of: chat.session?.id) { clearDraft() }
        .onChange(of: chat.pending?.requestId) { answer = "" }
        .onChange(of: chat.controls.canStop) { if !chat.controls.canStop { confirmingStop = false } }
    }

    private func header(_ session: AgentChatSession) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Agent conversation", tableName: "AgentChat", bundle: .cherry).fontWeight(.semibold)
                status(session).font(.caption).foregroundStyle(Color.soft)
            }
            Spacer()
            if confirmingStop, chat.controls.canStop {
                Button(String(localized: "Cancel", table: "Common", bundle: .cherry)) { confirmingStop = false }
                Button(String(localized: "Confirm stop", table: "AgentChat", bundle: .cherry), role: .destructive) {
                    confirmingStop = false
                    Task { _ = await chat.perform(.stop, socket: context.socket) }
                }
                .disabled(!chat.canAct)
            } else {
                Button(String(localized: "Stop", table: "AgentChat", bundle: .cherry)) { confirmingStop = true }
                    .disabled(!chat.controls.canStop || !chat.canAct)
            }
        }
        .buttonStyle(.glass)
    }

    private func status(_ session: AgentChatSession) -> Text {
        if session.status.settled { return Text("Finished", tableName: "AgentChat", bundle: .cherry) }
        if chat.quotaDeadline != nil, session.status.state == "error" {
            return Text("Paused", tableName: "AgentChat", bundle: .cherry)
        }
        switch session.status.state {
        case "running": return Text("Running", tableName: "AgentChat", bundle: .cherry)
        case "waiting": return Text("Waiting for an answer", tableName: "AgentChat", bundle: .cherry)
        case "idle": return Text("Idle", tableName: "AgentChat", bundle: .cherry)
        case "error": return Text("Error", tableName: "AgentChat", bundle: .cherry)
        default: return Text("Status unavailable", tableName: "AgentChat", bundle: .cherry)
        }
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(chat.transcript.lines) { line in
                        row(line.content)
                    }
                }
                .padding(12)
            }
            .defaultScrollAnchor(.bottom)
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: chat.transcript.cursor) {
                if let last = chat.transcript.lines.last { scroll.scrollTo(last.id, anchor: .bottom) }
            }
        }
        .frame(height: 260)
        .background(.white.opacity(0.06), in: .rect(cornerRadius: 12))
        .textSelection(.enabled)
    }

    @ViewBuilder private func row(_ content: AgentTranscript.Line.Content) -> some View {
        switch content {
        case .message(let text):
            entry(Text("Agent", tableName: "AgentChat", bundle: .cherry), text: text)
        case .tool(let name, let summary):
            entry(Text("Tool", tableName: "AgentChat", bundle: .cherry), text: [name, summary].compactMap { $0 }.joined(separator: " · "))
        case .question(let text, let options):
            entry(Text("Question", tableName: "AgentChat", bundle: .cherry), text: ([text] + options).joined(separator: "\n"))
        case .answer(let text):
            entry(Text("You", tableName: "AgentChat", bundle: .cherry), text: text)
        case .turnEnded(let text):
            entry(Text("Turn ended", tableName: "AgentChat", bundle: .cherry), text: text)
        case .error(let text):
            entry(Text("Error", tableName: "AgentChat", bundle: .cherry).foregroundStyle(Color.amber), text: text)
        }
    }

    private func entry(_ title: Text, text: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            title.font(.caption.weight(.semibold)).foregroundStyle(Color.soft)
            if let text, !text.isEmpty {
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func composer(_ pending: AgentChatRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let approval = pending.approval { Text(verbatim: approval.prompt) }
            ForEach(Array(pending.questions.enumerated()), id: \.offset) { _, question in
                Text(verbatim: question.question).fontWeight(.medium)
                if !question.options.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(Array(question.options.enumerated()), id: \.offset) { _, option in
                            Button { answer = option } label: { Text(verbatim: option) }
                                .buttonStyle(.glass)
                        }
                    }
                }
            }
            TextField(String(localized: "Your answer", table: "AgentChat", bundle: .cherry), text: $answer, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
            Button(String(localized: "Send answer", table: "AgentChat", bundle: .cherry)) {
                let text = answer
                Task { if await chat.perform(.answer(pending, text), socket: context.socket) { answer = "" } }
            }
            .buttonStyle(.glassProminent)
            .tint(Color.cherry)
            .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .disabled(!chat.canAct)
    }

    private func commandError(_ command: AgentCardChat.Command) -> some View {
        Group {
            switch command {
            case .answer: Text("The answer could not be sent.", tableName: "AgentChat", bundle: .cherry)
            case .stop: Text("The agent could not be stopped.", tableName: "AgentChat", bundle: .cherry)
            }
        }
        .foregroundStyle(Color.amber)
    }

    private func clearDraft() {
        answer = ""
        confirmingStop = false
    }
}
