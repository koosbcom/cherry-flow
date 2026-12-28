import AppKit
import CherryCore
import SwiftUI

// CF-650: `--onboarding-test` opens only the Provider setup window, on a new and empty test home. The board, the
// dispatcher kits, CherryAgent, the CLI link and notifications never start, and `AppModel` is never made, so it can run
// next to the normal app.

@MainActor
enum OnboardingTestApp {
    /// Runs the test-mode app until its window closes. Never returns.
    static func run() -> Never {
        // No saved windows: this process leaves nothing for the normal app to restore.
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["ApplePersistenceIgnoreState"] = true
        arguments["NSQuitAlwaysKeepsWindows"] = false
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let app = NSApplication.shared
        let delegate = OnboardingTestDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        exit(0)
    }
}

@MainActor
private final class OnboardingTestDelegate: NSObject, NSApplicationDelegate {
    private var window: OnboardingWindow?
    private var host: OnboardingTestHost?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let mode = OnboardingTestMode(run: OnboardingTestMode.runName())
        do {
            try mode.create()
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "The test home could not be made.", table: "OnboardingTest", bundle: .cherry)
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        let host = OnboardingTestHost(mode: mode)
        self.host = host
        let window = OnboardingWindow(host: host, testMode: mode) { [weak self] closed in
            self?.window = nil
            DispatchQueue.main.async { Self.offerDelete(mode, stopped: { await closed.stopped() }) }
        }
        self.window = window
        window.show()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Finish and Close both end here: Delete test data removes only this run's folder.
    private static func offerDelete(_ mode: OnboardingTestMode, stopped: @escaping @MainActor @Sendable () async -> Void) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete test data?", table: "OnboardingTest", bundle: .cherry)
        alert.informativeText = String(localized: "This removes only this run's folder: \(mode.home.path)", table: "OnboardingTest", bundle: .cherry)
        alert.addButton(withTitle: String(localized: "Delete test data", table: "OnboardingTest", bundle: .cherry))
        alert.addButton(withTitle: String(localized: "Keep test data", table: "OnboardingTest", bundle: .cherry))
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return NSApp.terminate(nil) }
        // Installs, sign-ins and checks still finishing could write into the run after it is gone: wait for them first.
        let waiting = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 70), styleMask: [.titled], backing: .buffered, defer: false)
        waiting.title = String(localized: "Delete test data", table: "OnboardingTest", bundle: .cherry)
        waiting.contentViewController = NSHostingController(rootView: HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Waiting for the test to stop…", tableName: "OnboardingTest", bundle: .cherry)
        }.padding(20))
        waiting.center()
        waiting.makeKeyAndOrderFront(nil)
        Task { @MainActor in
            do {
                try await mode.deleteTestData(after: stopped)
            } catch {
                waiting.close()
                let failed = NSAlert()
                failed.messageText = String(localized: "The test data could not be deleted.", table: "OnboardingTest", bundle: .cherry)
                failed.runModal()
            }
            NSApp.terminate(nil)
        }
    }
}

/// The test home stands in for the app's settings: nothing is registered yet, and Finish saves inside the test home.
@MainActor
final class OnboardingTestHost: OnboardingHost {
    let mode: OnboardingTestMode
    init(mode: OnboardingTestMode) { self.mode = mode }
    var registeredOnboardingProviders: [AgentProvider] { [] }
    func saveOnboarding(connected: [AgentProvider]) throws { try mode.saveOnboarding(connected: connected) }
}

/// The "Test mode" label at the top of the window, with the test home it works on.
struct OnboardingTestBanner: View {
    let mode: OnboardingTestMode

    var body: some View {
        HStack(spacing: 10) {
            Text("Test mode", tableName: "OnboardingTest", bundle: .cherry)
                .font(.callout.weight(.bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(.orange.opacity(0.85), in: Capsule())
                .foregroundStyle(.black)
            Text("Nothing here touches your real settings. Test home: \(mode.home.path)", tableName: "OnboardingTest", bundle: .cherry)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

/// S1 to S5 with Passed and Failed, the invented key for S3, and Copy result.
struct OnboardingTestPanel: View {
    let session: OnboardingSession
    @State private var results: [OnboardingTestScenario: OnboardingTestResult] = [:]
    @State private var copied = false
    @State private var keyFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Scenarios", tableName: "OnboardingTest", bundle: .cherry)
                .font(.headline)
            ForEach(OnboardingTestScenario.allCases, id: \.self) { scenario in
                HStack(spacing: 10) {
                    Text(verbatim: scenario.rawValue).font(.callout.monospaced().weight(.semibold))
                    title(scenario).font(.callout)
                    Spacer(minLength: 8)
                    resultButton(scenario, .passed)
                    resultButton(scenario, .failed)
                }
            }
            HStack(spacing: 10) {
                Button {
                    addKey()
                } label: {
                    Text("Add an invented API key (S3)", tableName: "OnboardingTest", bundle: .cherry)
                }
                Button {
                    copyResult()
                } label: {
                    Text("Copy result", tableName: "OnboardingTest", bundle: .cherry)
                }
                if copied {
                    Text("Copied", tableName: "OnboardingTest", bundle: .cherry).foregroundStyle(.secondary)
                }
                if keyFailed {
                    Text("Could not add the invented key.", tableName: "OnboardingTest", bundle: .cherry).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        }
        .padding(14)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    private func title(_ scenario: OnboardingTestScenario) -> Text {
        switch scenario {
        case .s1: Text("Claude Code from nothing", tableName: "OnboardingTest", bundle: .cherry)
        case .s2: Text("Codex without npm or Homebrew", tableName: "OnboardingTest", bundle: .cherry)
        case .s3: Text("Paid key fixed with a copy", tableName: "OnboardingTest", bundle: .cherry)
        case .s4: Text("No internet and cancelled sign-in", tableName: "OnboardingTest", bundle: .cherry)
        case .s5: Text("GitHub from nothing", tableName: "OnboardingTest", bundle: .cherry)
        }
    }

    @ViewBuilder
    private func resultButton(_ scenario: OnboardingTestScenario, _ result: OnboardingTestResult) -> some View {
        let chosen = results[scenario] == result
        let button = Button {
            results[scenario] = chosen ? nil : result
            copied = false
        } label: {
            switch result {
            case .passed: Text("Passed", tableName: "OnboardingTest", bundle: .cherry)
            case .failed: Text("Failed", tableName: "OnboardingTest", bundle: .cherry)
            }
        }
        .controlSize(.small)
        if chosen {
            button.buttonStyle(.borderedProminent).tint(result == .passed ? .green : .red)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    private func addKey() {
        guard let mode = session.testMode else { return }
        do {
            try mode.addInventedAPIKey()
            keyFailed = false
            session.refresh()
        } catch {
            keyFailed = true
        }
    }

    private func copyResult() {
        let commit = Bundle.main.object(forInfoDictionaryKey: "CherryFlowCommit") as? String
        let report = onboardingTestReport(commit: commit, results: results, lastMessage: session.lastMessage)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        copied = true
    }
}
