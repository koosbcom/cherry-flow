import AppKit
import CherryCore
import OSLog
import SwiftUI

/// Starts reading without waiting for a window, and stays quiet when macOS starts the app at login.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var onboardingWindow: OnboardingWindow?
    private var startup: Task<Void, Never>?
    private var checkedOnboarding = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == AEEventID(kAEOpenApplication) && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        if atLogin {
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.async { for window in NSApp.windows where window.canBecomeMain { window.close() } }
        }
        _ = FlyProbe.cards // a wrong --fly-probe command line stops here, before any data is read
        _ = DeliverableProbe.folder // likewise for --deliverable-probe
        _ = VisualPlanProbe.folder // and for --visual-plan-probe
        MenuBarItem.shared.install(model: AppModel.shared)
        if BoardPerf.active { NSApp.activate() }
        AppModel.shared.sweepSessionClonesAtLaunch()
        startup = AppModel.shared.start()
        VisualPlanProbe.start(model: AppModel.shared) // only with --visual-plan-probe (CF-591); it waits for the sample board
        // CF-600: the first run replaces the provider setup window; a Mac with a dispatcher or projects opens as before (S5).
        let firstRun = AppModel.shared.loadFirstRunInputs()
        let launch = firstRunLaunch(arguments: CommandLine.arguments, dispatcherInstalled: firstRun.dispatcherInstalled,
                                    hasProjects: firstRun.hasProjects, state: firstRun.state)
        AppModel.shared.showFirstRunLaunch(launch)
        switch launch {
        case .open(let step):
            checkedOnboarding = true // the first run's own AI step stands in for it, so it never opens this session
            AppModel.shared.prepareFirstRun(at: step)
            AppModel.shared.firstRunOpen = true // at login it waits, and shows the first time the window opens
            if !atLogin { AppModel.shared.showWindow() }
        default:
            let requested = CommandLine.arguments.contains("--onboarding")
            if requested || !atLogin { openOnboardingIfNeeded(requested: requested) }
        }
        installDispatcherKits()
    }

    private func openOnboardingIfNeeded(requested: Bool = false) {
        let model = AppModel.shared
        guard !checkedOnboarding, requested || !model.sample else { return }
        checkedOnboarding = true
        Task {
            await startup?.value
            startup = nil
            if !requested {
                guard await model.needsOnboarding() else { return }
            }
            let onboarding = OnboardingWindow(model: model)
            onboardingWindow = onboarding
            onboarding.show()
        }
    }

    private func installDispatcherKits() {
        let model = AppModel.shared
        guard !model.sample else { return }
        let dispatcher = AppModel.support.appendingPathComponent("dispatcher", isDirectory: true)
        Task {
            var warning: String?
            for name in ["task-clone", "native-agents"] {
                guard let kit = Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "kits") else { continue }
                let result = await Task.detached(priority: .utility) {
                    let node = ToolPaths.locate("node", in: ToolPaths.standardRoots)
                    return applyKit(dispatcher: dispatcher, kit: kit, node: node, runner: ProcessRunner(environment: [:]))
                }.value
                let log = Logger(subsystem: "app.cherryflow.mac", category: name)
                switch result {
                case .notInstalled: log.info("Dispatcher not installed")
                case .alreadyApplied: log.info("Kit already applied")
                case .applied: log.info("Kit applied")
                case .failed(let reason):
                    log.error("Kit failed: \(reason)")
                    warning = reason
                }
                if warning != nil { break }
            }
            model.kitInstallWarning = warning
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { AppModel.shared.showWindow() }
        // A first run kept from a login launch shows in that window; the provider setup window stays shut (CF-600).
        if !AppModel.shared.firstRunOpen { openOnboardingIfNeeded() }
        return hasVisibleWindows
    }
}

/// The menu bar glyph: two cherries with their stems and a leaf, like the app icon. A template image, so macOS tints it
/// for light and dark menu bars. Drawn in 18 × 18 points with y up; the shape was checked at 1× and 2× (2026-12-11).
@MainActor enum MenuGlyph {
    static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }
            func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> NSBezierPath { NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)) }
            NSColor.black.set()
            let stems = NSBezierPath()
            stems.lineWidth = 1.2; stems.lineCapStyle = .round
            stems.move(to: p(5.9, 9.1)); stems.curve(to: p(10.6, 15.2), controlPoint1: p(6.3, 12.4), controlPoint2: p(8.4, 14.4))
            stems.move(to: p(12.6, 9.9)); stems.curve(to: p(10.6, 15.2), controlPoint1: p(12.4, 12.4), controlPoint2: p(11.6, 14.0))
            stems.stroke()
            let leaf = NSBezierPath()
            leaf.move(to: p(10.8, 15.4))
            leaf.curve(to: p(16.6, 16.4), controlPoint1: p(12.0, 17.9), controlPoint2: p(15.0, 17.6))
            leaf.curve(to: p(10.8, 15.4), controlPoint1: p(15.0, 14.9), controlPoint2: p(12.4, 14.6))
            leaf.fill()
            circle(5.4, 5.2, 4.1).fill()
            // A thin gap where the right cherry sits in front of the left one.
            NSGraphicsContext.current?.compositingOperation = .clear
            circle(12.2, 6.0, 5.0).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            circle(12.2, 6.0, 4.1).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Cherry Flow"
        return image
    }()
}

/// Runs before SwiftUI builds the app, so the CoreText hook is in place before any text, and the probe
/// answers before `AppModel.shared` opens a window or reads data.
@main
enum Launch {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.count >= 3, arguments[1] == "--chat-read-material" {
            let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
            let reader = ChatMaterialReader(folder: folder, paths: Array(arguments.dropFirst(3)))
            while let line = readLine() {
                if let reply = reader.handle(line) {
                    FileHandle.standardOutput.write(reply + Data([10]))
                }
            }
            return
        }
        BoardPerf.prepare()
        Localization.installCoreText()
        // `--fly-probe-still`: Reduce Motion on for this process only, the way `-reduceMotion YES` does, before AppKit or SwiftUI
        // read it, so every view sees it as with the system setting on. The system setting itself is left alone (CF-335).
        if CommandLine.arguments.contains("--fly-probe"), CommandLine.arguments.contains("--fly-probe-still") {
            var args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            args["reduceMotion"] = true
            UserDefaults.standard.setVolatileDomain(args, forName: UserDefaults.argumentDomain)
        }
        // `--visual-plan-probe`: Reduce Transparency on for this process only, so the feature flow is drawn without glass and
        // the probe's screenshots, which AppKit draws again, show it. The system setting is left alone (CF-591).
        if CommandLine.arguments.contains("--visual-plan-probe") {
            var args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            args["reduceTransparency"] = true
            UserDefaults.standard.setVolatileDomain(args, forName: UserDefaults.argumentDomain)
        }
        if CommandLine.arguments.contains("--l10n-probe") {
            print(Localization.probe().joined(separator: "\n"))
            exit(0)
        }
        CherryFlowApp.main()
    }
}

struct CherryFlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let model = AppModel.shared

    var body: some Scene {
        Window(Text(verbatim: "Cherry Flow"), id: "main") {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1120, minHeight: 720)
        }
        // The probes need the window open at launch, whatever the last run left in the saved state.
        .defaultLaunchBehavior(BoardPerf.active || VisualPlanProbe.on ? .presented : .automatic)
        .restorationBehavior(BoardPerf.active || VisualPlanProbe.on ? .disabled : .automatic)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands { GoCommands(model: model) }

        Settings {
            SettingsView().environment(model).preferredColorScheme(.dark)
        }
        .commandsRemoved() // its own item says "Ajustes…" in pt-BR; GoCommands puts back one item, named after the screen
    }
}

private struct GoCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu(Text("Go", tableName: "Shell", bundle: .cherry)) {
            ForEach(Array(Screen.allCases.enumerated()), id: \.element) { i, screen in
                Button(screen.title) {
                    guard model.closeFirstRun() else { return } // the first run covers every screen too; unsaved answers keep it open
                    model.closeFeatureFlow() // the flow covers every screen; its draft is kept
                    model.addingProject = false // so does Add project…; its draft is kept too
                    model.screen = screen
                    model.openTask = nil
                    model.showWindow() // it may be closed while the menu bar item keeps the app running
                }
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
        }
        // SwiftUI's own item says "Ajustes…" in pt-BR; the app calls the screen "Configurações".
        CommandGroup(replacing: .appSettings) {
            SettingsLink { Text("Settings…", tableName: "Shell", bundle: .cherry) }
                .keyboardShortcut(",", modifiers: .command)
        }
        // The standard Mac "new" place and shortcut. New task is gone, so ⌘N is free.
        CommandGroup(replacing: .newItem) {
            Button(String(localized: "New Feature…", table: "Shell", bundle: .cherry)) {
                guard model.closeFirstRun() else { return }
                model.showWindow()
                model.openFeatureFlow()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(!model.canPlanFeatures)
            Button(String(localized: "Add Project…", table: "Shell", bundle: .cherry)) {
                guard model.closeFirstRun() else { return }
                openAddProject(model)
            }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
    }
}
