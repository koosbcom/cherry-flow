import CherryCore
import SwiftUI

struct OnboardingView: View {
    let session: OnboardingSession
    let close: () -> Void
    @State private var showsAntigravityTerms = false
    /// The fix question each target was last answered for (Fix, Not now or Esc), so the alert asks once per click.
    @State private var answeredFix: [OnboardingTarget: [ConfigIssue]] = [:]
    /// The fix question on screen. Its answer is tied to this target, so dismissing it never answers the next one.
    @State private var shownFix: PendingFix?

    /// The button size and gap from the three-button screen, four in one row in the 1000-point window (decided).
    private static let buttonWidth: CGFloat = 236
    private static let buttonSpacing: CGFloat = 16
    private static let padding: CGFloat = 30
    /// 4 × 236 + 3 × 16 = 992 points, so the row reaches past the 30-point padding to 4 points from each edge.
    private static var rowInset: CGFloat {
        let count = CGFloat(OnboardingTarget.all.count)
        return padding - (1000 - count * buttonWidth - (count - 1) * buttonSpacing) / 2
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                if let mode = session.testMode { OnboardingTestBanner(mode: mode) }
                Text("Connect your providers", tableName: "Onboarding", bundle: .cherry)
                    .font(.system(size: 32, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text("Choose a provider to sign in with your subscription.", tableName: "Onboarding", bundle: .cherry)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .top, spacing: Self.buttonSpacing) {
                ForEach(OnboardingTarget.all, id: \.self) { target in
                    targetButton(target)
                        .frame(width: Self.buttonWidth)
                }
            }
            .padding(.horizontal, -Self.rowInset)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(OnboardingTarget.all, id: \.self) { target in
                    if case .problem(let problem) = session.states[target] {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                            Text(verbatim: target.displayName).fontWeight(.semibold)
                            Text(verbatim: problem.message)
                            Spacer(minLength: 8)
                            Button {
                                answeredFix[target] = nil
                                session.retry(target)
                            } label: {
                                Text("Try again", tableName: "Onboarding", bundle: .cherry)
                            }
                            .disabled(session.busy.contains(target))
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

            if session.testMode != nil { OnboardingTestPanel(session: session) }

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
        .padding(Self.padding)
        .frame(width: 1000)
        .background {
            LinearGradient(colors: [Color(nsColor: .controlBackgroundColor), Color(nsColor: .windowBackgroundColor)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .alert(Text("Antigravity terms", tableName: "Onboarding", bundle: .cherry), isPresented: $showsAntigravityTerms) {
            Button(role: .cancel) {} label: {
                Text("Cancel", tableName: "Common", bundle: .cherry)
            }
            Button {
                session.connect(.agent(.antigravity), acceptsTerms: true)
            } label: {
                Text("Connect anyway", tableName: "Onboarding", bundle: .cherry)
            }
        } message: {
            Text("Antigravity is optional. Third-party use may be restricted by its terms. Cherry Flow uses the official CLI through ACP.",
                 tableName: "Onboarding", bundle: .cherry)
        }
        .onAppear { showNextFix() }
        .onChange(of: pendingFix) { showNextFix() }
        .alert(fixTitle, isPresented: showsFix, presenting: shownFix) { pending in
            Button {
                answeredFix[pending.target] = pending.issues
                if session.states[pending.target] == .needsFix(pending.issues) { session.applyFix(pending.target) }
            } label: {
                Text("Fix", tableName: "Onboarding", bundle: .cherry)
            }
            Button(role: .cancel) {
                answeredFix[pending.target] = pending.issues
            } label: {
                Text("Not now", tableName: "Onboarding", bundle: .cherry)
            }
        } message: { pending in
            Text(verbatim: pending.issues.map(\.summary).joined(separator: "\n\n"))
        }
    }

    /// The first target asking to fix its settings that the person has not answered yet.
    private var pendingFix: PendingFix? {
        for target in OnboardingTarget.all {
            if case .needsFix(let issues) = session.states[target], answeredFix[target] != issues {
                return PendingFix(target: target, issues: issues)
            }
        }
        return nil
    }

    private var showsFix: Binding<Bool> {
        Binding {
            shownFix != nil
        } set: { shown in
            guard !shown, let pending = shownFix else { return }
            // Esc or a click outside counts as Not now, for the target this alert showed and no other.
            answeredFix[pending.target] = pending.issues
            shownFix = nil
            // The next target's question waits until this alert has gone.
            DispatchQueue.main.async { showNextFix() }
        }
    }

    /// Only fills an empty slot: while an alert is up its question stays, and only its dismissal clears it.
    private func showNextFix() {
        if shownFix == nil { shownFix = pendingFix }
    }

    private var fixTitle: Text {
        guard let pending = shownFix else { return Text(verbatim: "") }
        return Text("\(pending.target.displayName) needs a quick fix", tableName: "Onboarding", bundle: .cherry)
    }

    private func targetButton(_ target: OnboardingTarget) -> some View {
        let state = session.states[target]
        let isBusy = session.busy.contains(target)
        return Button {
            switch state {
            case .needsConsent?: showsAntigravityTerms = true
            // Asks again: the click reopens the fix question instead of fixing without it.
            case .needsFix?: answeredFix[target] = nil
            default:
                answeredFix[target] = nil
                session.connect(target)
            }
        } label: {
            VStack(spacing: 12) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: target.symbol)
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

                Text(verbatim: target.displayName)
                    .font(.system(size: 20, weight: .semibold))
                HStack(spacing: 6) {
                    if isBusy {
                        ProgressView().controlSize(.mini).tint(.white).accessibilityHidden(true)
                    }
                    status(state, isBusy: isBusy)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 158)
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(OnboardingButtonStyle(colors: target.colors))
        .disabled(isBusy || state == .connected || state == .notAvailableInTestMode)
    }

    private func status(_ state: OnboardingState?, isBusy: Bool) -> Text {
        switch state {
        case .none: Text("Checking…", tableName: "Onboarding", bundle: .cherry)
        case .needsConsent: Text("Optional · Review terms", tableName: "Onboarding", bundle: .cherry)
        case .notFound: Text("Install and sign in", tableName: "Onboarding", bundle: .cherry)
        case .waitingForAppleTools: Text("Waiting for the Apple tools…", tableName: "Onboarding", bundle: .cherry)
        case .installing: Text("Installing…", tableName: "Onboarding", bundle: .cherry)
        case .updating: Text("Updating…", tableName: "Onboarding", bundle: .cherry)
        case .needsLogin: isBusy
            ? Text("Opening sign-in…", tableName: "Onboarding", bundle: .cherry)
            : Text("Sign in", tableName: "Onboarding", bundle: .cherry)
        case .waitingForLogin: Text("Waiting for you to sign in…", tableName: "Onboarding", bundle: .cherry)
        case .connected: Text("Connected", tableName: "Onboarding", bundle: .cherry)
        case .needsFix: Text("Needs a quick fix", tableName: "Onboarding", bundle: .cherry)
        case .fixing: Text("Fixing…", tableName: "Onboarding", bundle: .cherry)
        case .problem: Text("Try again", tableName: "Onboarding", bundle: .cherry)
        case .notAvailableInTestMode: Text("Not available in test mode", tableName: "Onboarding", bundle: .cherry)
        }
    }
}

/// The fix question shown in the alert: whose settings, and the issues found.
private struct PendingFix: Equatable {
    let target: OnboardingTarget
    let issues: [ConfigIssue]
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

private extension OnboardingTarget {
    var displayName: String {
        switch self {
        case .agent(let provider): provider.displayName
        case .github: "GitHub"
        }
    }

    var symbol: String {
        switch self {
        case .agent(.claudeAgent): "sun.max"
        case .agent(.codex): "chevron.left.forwardslash.chevron.right"
        case .agent(.antigravity): "sparkles"
        case .github: "arrow.triangle.branch"
        }
    }

    var colors: [Color] {
        switch self {
        case .agent(.claudeAgent):
            [Color(red: 0.64, green: 0.29, blue: 0.19), Color(red: 0.35, green: 0.12, blue: 0.09)]
        case .agent(.codex):
            [Color(red: 0.19, green: 0.44, blue: 0.37), Color(red: 0.07, green: 0.25, blue: 0.22)]
        case .agent(.antigravity):
            [Color(red: 0.33, green: 0.36, blue: 0.65), Color(red: 0.16, green: 0.19, blue: 0.40)]
        case .github:
            [Color(red: 0.27, green: 0.29, blue: 0.33), Color(red: 0.09, green: 0.10, blue: 0.12)]
        }
    }
}
