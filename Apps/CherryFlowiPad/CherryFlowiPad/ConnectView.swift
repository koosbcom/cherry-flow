import SwiftUI

/// First run: paste the pairing string from Settings ▸ iPad on the Mac, then Connect.
struct ConnectView: View {
    @Environment(Connection.self) private var connection
    @State private var pairing = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("cherryflow-pair:v1:…", text: $pairing, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                        .lineLimit(2...5)
                } header: {
                    Text("Pairing string")
                } footer: {
                    Text("On the Mac, open Settings ▸ iPad ▸ Share with iPad, choose Add an iPad, and paste the string here.")
                }

                Section {
                    Button {
                        Task { await connection.connect(pairing: pairing) }
                    } label: {
                        if connection.isChecking { ProgressView() } else { Text("Connect") }
                    }
                    .disabled(pairing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || connection.isChecking)
                }

                if let message = connection.message, !message.connected {
                    Section { Label(message.text, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                }

                if connection.savedURL != nil {
                    Section {
                        Button("Try again") { Task { await connection.checkSaved() } }
                            .disabled(connection.isChecking)
                        Button("Disconnect", role: .destructive) { connection.disconnect() }
                    }
                }
            }
            .navigationTitle("Connect to your Mac")
        }
    }
}
