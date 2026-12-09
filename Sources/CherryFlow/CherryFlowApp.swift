import AppKit
import CherryCore
import SwiftUI

/// Starts reading without waiting for a window, and stays quiet when macOS starts the app at login.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == AEEventID(kAEOpenApplication) && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        if atLogin {
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.async { for window in NSApp.windows where window.canBecomeMain { window.close() } }
        }
        AppModel.shared.start()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { AppModel.shared.showWindow() }
        return hasVisibleWindows
    }
}

/// Always on screen, so it can open the window for everyone else.
private struct MenuLabel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @ViewBuilder var body: some View {
        Image(systemName: model.warnings.isEmpty ? "circle.grid.2x1.fill" : "exclamationmark.triangle.fill")
        Text(model.loaded ? "\(model.allDecisions.count)" : "?")
            .onAppear { model.openMain = { openWindow(id: "main") } }
    }
}

@main
struct CherryFlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let model = AppModel.shared

    var body: some Scene {
        Window("Cherry Flow", id: "main") {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1120, minHeight: 720)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands { GoCommands(model: model) }

        MenuBarExtra {
            MenuPanel()
                .environment(model)
                .preferredColorScheme(.dark)
        } label: {
            MenuLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView().environment(model).preferredColorScheme(.dark)
        }
    }
}

private struct GoCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Go") {
            ForEach(Array(Screen.allCases.enumerated()), id: \.element) { i, screen in
                Button(screen.rawValue) {
                    model.closeFeatureFlow() // the flow covers every screen; its draft is kept
                    model.screen = screen
                    model.openTask = nil
                    model.showWindow() // it may be closed while the menu bar item keeps the app running
                }
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
        }
        // The standard Mac "new" place and shortcut. New task is gone, so ⌘N is free.
        CommandGroup(replacing: .newItem) {
            Button("New Feature…") {
                model.showWindow()
                model.openFeatureFlow()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(!model.canPlanFeatures)
        }
    }
}
