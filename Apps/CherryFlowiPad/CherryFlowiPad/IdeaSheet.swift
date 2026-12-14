import CherryCore
import SwiftUI

/// A feature idea for the Mac: a project from the board, a title and the idea. The Mac keeps it and turns it into a New feature
/// draft, where the interview goes on.
struct IdeaSheet: View {
    let model: RemoteBoardModel
    @State private var project = ""
    @State private var title = ""
    @State private var idea = ""
    @State private var message: String?
    @State private var sent = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Group {
                        Picker("Project", selection: $project) {
                            Text("No project").tag("")
                            ForEach(model.projects, id: \.self) { Text($0).tag($0) }
                        }
                        TextField("Title", text: $title)
                    }
                    .disabled(model.ideaSending)
                } footer: {
                    if model.projects.isEmpty { Text("Projects come from the board. Without one, your Mac asks which it is.") }
                }
                Section("Idea") {
                    TextField("What should it do, and for whom?", text: $idea, axis: .vertical)
                        .lineLimit(5...14)
                }
                // Nothing changes while it is on its way, so what is cleared after a send is exactly what was sent.
                .disabled(model.ideaSending)
                Section {
                    Button {
                        Task { await send() }
                    } label: {
                        HStack {
                            Text("Send")
                            if model.ideaSending { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(model.ideaSending || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    if let message {
                        Label(message, systemImage: sent ? "checkmark.circle" : "exclamationmark.triangle")
                            .foregroundStyle(sent ? Color.green : Color.orange)
                    }
                }
            }
            .navigationTitle("New idea")
            // The "Sent" line stays until the next idea is started; clearing the fields after a send does not count.
            .onChange(of: title) { _, new in if sent, !new.isEmpty { message = nil; sent = false } }
            .onChange(of: idea) { _, new in if sent, !new.isEmpty { message = nil; sent = false } }
        }
    }

    private func send() async {
        let result = await model.sendIdea(project: project.isEmpty ? nil : project, title: title, idea: idea)
        message = result.message
        sent = result.sent
        // The idea is on the Mac now; what is typed stays until then, so nothing is lost on a failure.
        if result.sent { title = ""; idea = "" }
    }
}
