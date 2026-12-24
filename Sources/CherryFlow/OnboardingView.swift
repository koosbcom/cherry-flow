import CherryCore
import SwiftUI

struct OnboardingView: View {
    let session: OnboardingSession
    let close: () -> Void
    @State private var showsAntigravityTerms = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Connect your providers", tableName: "Onboarding", bundle: .cherry)
                    .font(.system(size: 32, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text("Choose a provider to sign in with your subscription.", tableName: "Onboarding", bundle: .cherry)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .top, spacing: 16) {
                ForEach(AgentProvider.allCases, id: \.self) { provider in
                    providerButton(provider)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(AgentProvider.allCases, id: \.self) { provider in
                    if let guidance = guidance(for: provider) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                            Text(verbatim: provider.displayName).fontWeight(.semibold)
                            guidance
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                if session.saveFailed {
                    Text("Could not save provider setup. Check that the app can write to Application Support, then retry.",
                         tableName: "Onboarding", bundle: .cherry)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)

            HStack {
                Spacer()
                Button {
                    if session.finish() { close() }
                } label: {
                    Text("Finish", tableName: "Onboarding", bundle: .cherry)
                        .padding(.horizontal, 14)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(session.connected.isEmpty)
            }
        }
        .padding(30)
        .frame(width: 800)
        .background {
            LinearGradient(colors: [Color(nsColor: .controlBackgroundColor), Color(nsColor: .windowBackgroundColor)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .alert(Text("Antigravity terms", tableName: "Onboarding", bundle: .cherry), isPresented: $showsAntigravityTerms) {
            Button(role: .cancel) {} label: {
                Text("Cancel", tableName: "Common", bundle: .cherry)
            }
            Button {
                session.connect(.antigravity, acceptsTerms: true)
            } label: {
                Text("Connect anyway", tableName: "Onboarding", bundle: .cherry)
            }
        } message: {
            Text("Antigravity is optional. Third-party use may be restricted by its terms. Cherry Flow uses the official CLI through ACP.",
                 tableName: "Onboarding", bundle: .cherry)
        }
    }

    private func providerButton(_ provider: AgentProvider) -> some View {
        let state = session.states[provider]
        let isBusy = session.busy.contains(provider)
        return Button {
            if state == .needsConsent { showsAntigravityTerms = true }
            else { session.connect(provider) }
        } label: {
            VStack(spacing: 12) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: provider.symbol)
                        .font(.system(size: 30, weight: .semibold))
                        .frame(width: 65, height: 65)
                        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 20))
                        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.2)) }
                    if state == .connected {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color(red: 0.08, green: 0.28, blue: 0.17), Color(red: 0.65, green: 0.98, blue: 0.74))
                            .offset(x: 9, y: -5)
                    }
                }
                .accessibilityHidden(true)

                Text(verbatim: provider.displayName)
                    .font(.system(size: 20, weight: .semibold))
                HStack(spacing: 6) {
                    if isBusy {
                        ProgressView().controlSize(.mini).tint(.white).accessibilityHidden(true)
                    }
                    status(state, isBusy: isBusy)
                        .lineLimit(1)
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 158)
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(OnboardingButtonStyle(colors: provider.colors))
        .disabled(isBusy || state == .connected)
    }

    private func status(_ state: OnboardingState?, isBusy: Bool) -> Text {
        switch state {
        case .none: Text("Checking…", tableName: "Onboarding", bundle: .cherry)
        case .needsConsent: Text("Optional · Review terms", tableName: "Onboarding", bundle: .cherry)
        case .notFound: Text("Install and sign in", tableName: "Onboarding", bundle: .cherry)
        case .installing: Text("Installing…", tableName: "Onboarding", bundle: .cherry)
        case .needsLogin: isBusy
            ? Text("Opening sign-in…", tableName: "Onboarding", bundle: .cherry)
            : Text("Sign in", tableName: "Onboarding", bundle: .cherry)
        case .loggingIn: Text("Waiting for browser sign-in…", tableName: "Onboarding", bundle: .cherry)
        case .connected: Text("Connected", tableName: "Onboarding", bundle: .cherry)
        case .tooOld: Text("Update required", tableName: "Onboarding", bundle: .cherry)
        case .apiKeyOnly: Text("API key detected", tableName: "Onboarding", bundle: .cherry)
        case .failed: Text("Try again", tableName: "Onboarding", bundle: .cherry)
        }
    }

    private func guidance(for provider: AgentProvider) -> Text? {
        switch session.states[provider] {
        case .tooOld:
            Text("Update Claude Code to 2.1.348 or later in Terminal, then retry.", tableName: "Onboarding", bundle: .cherry)
        case .apiKeyOnly:
            switch provider {
            case .claudeAgent:
                Text("Remove any API key or apiKeyHelper from your Claude Code configuration, sign in with your subscription, then retry.",
                     tableName: "Onboarding", bundle: .cherry)
            case .codex:
                Text("Sign out of Codex in Terminal, sign back in with ChatGPT, then retry.", tableName: "Onboarding", bundle: .cherry)
            case .antigravity:
                Text("Remove the Gemini model provider from your Antigravity settings to use your subscription.",
                     tableName: "Onboarding", bundle: .cherry)
            }
        case .failed(let message):
            Text(verbatim: message)
        default:
            nil
        }
    }
}

private struct OnboardingButtonStyle: ButtonStyle {
    let colors: [Color]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = isEnabled && configuration.isPressed
        let lifted = isEnabled && hovered
        let shape = RoundedRectangle(cornerRadius: 22)
        return configuration.label
            .background {
                shape.fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .background {
                shape.fill(colors[1].shadow(.drop(color: .black.opacity(0.23), radius: 9, x: 0, y: 6)))
                    .offset(y: 6)
            }
            .overlay {
                shape.strokeBorder(.white.opacity(lifted ? 0.42 : 0.2))
            }
            .contentShape(shape)
            .padding(.bottom, 6)
            .rotation3DEffect(.degrees(reduceMotion ? 0 : pressed ? -4 : lifted ? 4 : 0), axis: (x: 1, y: -0.4, z: 0))
            .offset(y: reduceMotion ? 0 : pressed ? 3 : lifted ? -2 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: pressed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: lifted)
            .onHover { hovered = $0 }
    }
}

private extension AgentProvider {
    var symbol: String {
        switch self {
        case .claudeAgent: "sun.max"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .antigravity: "sparkles"
        }
    }

    var colors: [Color] {
        switch self {
        case .claudeAgent:
            [Color(red: 0.64, green: 0.29, blue: 0.19), Color(red: 0.35, green: 0.12, blue: 0.09)]
        case .codex:
            [Color(red: 0.19, green: 0.44, blue: 0.37), Color(red: 0.07, green: 0.25, blue: 0.22)]
        case .antigravity:
            [Color(red: 0.33, green: 0.36, blue: 0.65), Color(red: 0.16, green: 0.19, blue: 0.40)]
        }
    }
}
