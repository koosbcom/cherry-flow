import SwiftUI

/// Shown once the Mac answers. The board itself comes in a later card.
struct BoardPlaceholderView: View {
    @Environment(Connection.self) private var connection

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("Connected to your Mac", systemImage: "checkmark.circle")
            } description: {
                Text(connection.savedURL?.host ?? "")
            }
            .navigationTitle("Cherry Flow")
            .toolbar {
                Button("Disconnect", role: .destructive) { connection.disconnect() }
            }
        }
    }
}
