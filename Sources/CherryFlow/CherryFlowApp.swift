import CherryCore
import SwiftUI

@main
struct CherryFlowApp: App {
    @State private var model = AppModel(sample: CommandLine.arguments.contains("--sample"))

    var body: some Scene {
        Window("Cherry Flow", id: "main") {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1120, minHeight: 720)
                .task { model.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands { GoCommands(model: model) }

        MenuBarExtra {
            MenuPanel()
                .environment(model)
                .preferredColorScheme(.dark)
        } label: {
            Image(systemName: "circle.grid.2x1.fill")
            Text(model.loaded ? "\(model.snapshot.decisions.count)" : "?")
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView().environment(model).preferredColorScheme(.dark)
        }
    }
}

private struct GoCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Go") {
            ForEach(Array(Screen.allCases.enumerated()), id: \.element) { i, screen in
                Button(screen.rawValue) {
                    model.screen = screen
                    model.openTask = nil
                    openWindow(id: "main") // it may be closed while the menu bar item keeps the app running
                }
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
        }
    }
}
