import SwiftUI

/// First run: paste the pairing string from Settings ▸ iPad on the Mac, then Connect. With a saved pairing that could not
/// reach the Mac, it offers Try again first and asks for a new string only when the Mac removed this iPad or the user asks.
struct ConnectView: View {
    @Environment(Connection.self) private var connection
    @State private var pairing = ""
    @State private var wantsNewPairing = false

    private var showsPasteField: Bool {
        !connection.hasSavedPairing || wantsNewPairing || connection.message?.needsNewPairing == true
    }

    var body: some View {
        NavigationStack {
            Form {
                if let message = connection.message, !message.connected {
                    Section { Label(message.text, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                }

                if connection.hasSavedPairing, let url = connection.savedURL, !showsPasteField {
                    Section {
                        Button {
                            connection.checkSaved()
                        } label: {
                            if connection.isChecking { ProgressView() } else { Text("Try again") }
                        }
                        .disabled(connection.isChecking)
                        Button("Use a new pairing string") { wantsNewPairing = true }
                    } header: {
                        Text("Paired with \(url.host ?? "your Mac")")
                    }
                }

                if showsPasteField {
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
                            connection.connect(pairing: pairing)
                        } label: {
                            if connection.isChecking { ProgressView() } else { Text("Connect") }
                        }
                        .disabled(pairing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || connection.isChecking)
                    }
                }

                if connection.savedURL != nil {
                    Section { Button("Disconnect", role: .destructive) { connection.disconnect() } }
                }
            }
            .navigationTitle("Connect to your Mac")
            .onChange(of: connection.savedURL) { _, url in if url == nil { wantsNewPairing = false; pairing = "" } }
        }
    }
}
