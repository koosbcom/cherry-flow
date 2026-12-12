import SwiftUI

@main
struct CherryFlowiPadApp: App {
    @State private var connection = Connection()

    var body: some Scene {
        WindowGroup {
            Group {
                if connection.isConnected {
                    BoardScreen(connection: connection)
                } else {
                    ConnectView()
                }
            }
            .environment(connection)
            // Only when the app is opened: no background refresh, push or widgets.
            .task { connection.checkSaved() }
        }
    }
}
