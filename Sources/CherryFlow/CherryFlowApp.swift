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

        MenuBarExtra {
            MenuPanel()
                .environment(model)
                .preferredColorScheme(.dark)
        } label: {
            Image(systemName: "circle.grid.2x1.fill")
            Text("\(model.snapshot.decisions.count)")
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView().environment(model).preferredColorScheme(.dark)
        }
    }
}
