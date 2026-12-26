import AppKit
import CherryCore
import SwiftUI

// CF-601: the AI step of the first run. Plain choices from firstRunAIChoices, connected ones first. Picking one goes
// through OnboardingSession; once it is connected the answer is saved and the preview starts. "Create a free ChatGPT
// account" opens chatgpt.com in the default browser, the only place this step leaves the app. No Terminal, tool name or
// technical message shows here: every phrase comes from firstRunAIMessage (S1).

/// The one page the AI step may open outside the app.
private let chatGPTSignUp = URL(string: "https://chatgpt.com/")

/// What the AI step tracks while it is on screen. Each answer is saved by AppModel as it changes (S3).
@MainActor
@Observable
final class FirstRunAIFlow {
    let session: OnboardingSession
    private let model: AppModel
    /// The AI picked last; its state drives the phrase under the choices.
    private(set) var chosen: AgentProvider?
    /// A plain phrase that replaces the state's own, such as "This AI can't be prepared here yet."
    private(set) var notice: String?
    /// Looking again at an AI that cannot be connected from here.
    private(set) var checking = false
    /// The ChatGPT sign-up page was opened, so "I created it, sign in" shows.
    private(set) var offeredAccount = false
    /// Settings could not be saved after the AI connected; the step stays.
    private(set) var saveFailed = false
    /// Bumped by every pick and by leaving the screen; a check that ends under an older number is dropped.
    private var attempt = 0

    init(model: AppModel) {
        self.model = model
        session = OnboardingSession(model: model)
    }

    var choices: [FirstRunAIChoice] { firstRunAIChoices(states: session.states) }

    /// Busy with the chosen AI: checking it again, or connecting it.
    var working: Bool { checking || chosen.map(session.busy.contains) == true }

    /// The phrase to show for the chosen AI, or nil when there is nothing to say.
    var message: String? {
        if saveFailed { return String(localized: "Your choice could not be kept. Check that the Mac has free space.", table: "FirstRunAI", bundle: .cherry) }
        if let notice { return notice }
        guard let chosen, firstRunAIConnectable.contains(chosen), let state = session.states[chosen], state != .connected else { return nil }
        return firstRunAIMessage(state)
    }

    /// "Try again" shows with every phrase except while the AI is still being prepared.
    var canRetry: Bool { chosen != nil && message != nil && !working }

    func start() { session.refresh() }

    /// Picking an AI. A connected one goes straight on; one this branch can connect in one click is connected; any
    /// other is looked at again, in case it was connected outside the app in the meantime.
    func choose(_ provider: AgentProvider) {
        guard !working else { return }
        attempt += 1
        let token = attempt
        chosen = provider
        notice = nil
        saveFailed = false
        if session.states[provider] == .connected { finish(provider); return }
        if firstRunAIConnectable.contains(provider) { session.connect(provider); return }
        checking = true
        Task {
            let state = await Task.detached { Onboarding.live().inspect(provider) }.value
            guard attempt == token else { return }
            checking = false
            guard chosen == provider else { return }
            if state == .connected { finish(provider) } else { notice = firstRunAINotPreparable }
        }
    }

    /// Called when the chosen AI's state changes while it connects.
    func stateChanged(_ state: OnboardingState?) {
        guard let chosen, state == .connected, notice == nil else { return }
        finish(chosen)
    }

    /// Back, Close or any other way off the screen: a check still running ends with no effect.
    func leave() {
        attempt += 1
        chosen = nil
        checking = false
    }

    func retry() {
        guard let chosen else { return }
        choose(chosen)
    }

    /// Opens the ChatGPT sign-up page in the default browser, then offers "I created it, sign in".
    func createChatGPTAccount() {
        guard let chatGPTSignUp else { return }
        NSWorkspace.shared.open(chatGPTSignUp)
        offeredAccount = true
    }

    private func finish(_ provider: AgentProvider) {
        let connected = firstRunAIProvidersToSave(
            chosen: provider, states: session.states, registered: model.registeredOnboardingProviders, pending: session.busy)
        saveFailed = !model.firstRunAIConnected(provider, connected: connected)
    }
}

/// Step 4: which AI will draw the screens.
struct FirstRunAIStep: View {
    @Environment(AppModel.self) private var model
    @State private var flow: FirstRunAIFlow?

    var body: some View {
        Group {
            if let flow { FirstRunAIChoices(flow: flow) }
        }
        .onAppear {
            if flow == nil { flow = FirstRunAIFlow(model: model) }
            flow?.start()
        }
        .onDisappear { flow?.leave() }
    }
}

private struct FirstRunAIChoices: View {
    let flow: FirstRunAIFlow

    var body: some View {
        VStack(spacing: 26) {
            FirstRunTitle(title: String(localized: "Which AI will draw your screens?", table: "FirstRunAI", bundle: .cherry),
                          subtitle: String(localized: "Pick the one you already use.", table: "FirstRunAI", bundle: .cherry))
            if flow.choices.isEmpty && !flow.session.busy.isEmpty {
                ProgressView { Text("Checking…", tableName: "FirstRunAI", bundle: .cherry) }
            }
            VStack(spacing: 12) {
                ForEach(flow.choices) { choice in row(choice) }
            }
            .frame(maxWidth: 460)
            status
            account
        }
        .onChange(of: flow.chosen.flatMap { flow.session.states[$0] }) { _, state in flow.stateChanged(state) }
    }

    private func row(_ choice: FirstRunAIChoice) -> some View {
        let chosen = flow.chosen == choice.provider
        return Button { flow.choose(choice.provider) } label: {
            HStack(spacing: 14) {
                Image(systemName: choice.ready ? "checkmark.circle.fill" : "sparkles").font(.title2).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: String(localized: "I use \(choice.label)", table: "FirstRunAI", bundle: .cherry))
                        .font(.title3.weight(.semibold))
                    if let status = choice.status {
                        Text(verbatim: status).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if chosen && flow.working { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .background(.white.opacity(chosen ? 0.18 : 0.08), in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(chosen ? Color.white.opacity(0.7) : .clear, lineWidth: 2) }
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .disabled(flow.working)
    }

    @ViewBuilder private var status: some View {
        if let message = flow.message {
            VStack(spacing: 10) {
                Text(verbatim: message).foregroundStyle(.yellow).multilineTextAlignment(.center)
                if flow.canRetry {
                    Button { flow.retry() } label: { Text(verbatim: firstRunAIRetry) }.buttonStyle(.glass)
                }
            }
        }
    }

    private var account: some View {
        VStack(spacing: 10) {
            Button { flow.createChatGPTAccount() } label: {
                Text("I don't have one: create a free ChatGPT account", tableName: "FirstRunAI", bundle: .cherry).padding(.vertical, 4)
            }
            .buttonStyle(.glass)
            if flow.offeredAccount {
                Text("Create your account in the browser, then come back here.", tableName: "FirstRunAI", bundle: .cherry)
                    .foregroundStyle(.secondary)
                Button { flow.choose(.codex) } label: {
                    Text("I created it, sign in", tableName: "FirstRunAI", bundle: .cherry).font(.title3.weight(.semibold)).padding(.horizontal, 18).padding(.vertical, 4)
                }
                .buttonStyle(.glassProminent)
                .disabled(flow.working)
            }
        }
    }
}
