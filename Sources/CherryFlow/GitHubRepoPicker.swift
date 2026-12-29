import CherryCore
import SwiftUI

/// The caller owns the ordered selection so it survives changes to the search.
struct GitHubRepoPicker: View {
    let state: GitHubPickerState
    @Binding var selection: [GitHubRepo]
    var excludedNames: Set<String> = []
    /// Opens Provider setup, where GitHub gets connected.
    var connect: () -> Void = { AppModel.shared.showProviderSetup() }
    let reload: () -> Void
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField(String(localized: "Search GitHub repositories", table: "GitHubRepos", bundle: .cherry), text: $query)
                    .textFieldStyle(.roundedBorder)
                Button(action: reload) {
                    Label {
                        Text("Reload repositories", tableName: "GitHubRepos", bundle: .cherry)
                    } icon: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .labelStyle(.iconOnly)
                .disabled(state.result == nil)
            }
            ForEach(state.notices, id: \.self) { notice in
                Text(verbatim: notice).font(.callout).foregroundStyle(Color.amber)
            }
            results
            Text("Selected repositories: \(selection.count)", tableName: "GitHubRepos", bundle: .cherry)
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var results: some View {
        switch state.result {
        case nil:
            HStack {
                ProgressView().controlSize(.small)
                Text("Loading GitHub repositories…", tableName: "GitHubRepos", bundle: .cherry)
            }
        case .ghMissing, .notLoggedIn:
            VStack(alignment: .leading, spacing: 8) {
                Text("GitHub is not connected yet.", tableName: "GitHubRepos", bundle: .cherry)
                    .foregroundStyle(Color.amber)
                HStack {
                    Button(action: connect) {
                        Text("Connect GitHub", tableName: "GitHubRepos", bundle: .cherry)
                    }
                    tryAgain
                }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: message).foregroundStyle(Color.amber).textSelection(.enabled)
                tryAgain
            }
        case .repos(let available):
            let repos = available.filter { !excludedNames.contains($0.fullName.lowercased()) }
            let matches = filterGitHubRepos(repos, query: query)
            if matches.isEmpty {
                if repos.isEmpty {
                    Text("No GitHub repositories available.", tableName: "GitHubRepos", bundle: .cherry)
                } else {
                    Text("No repositories match your search.", tableName: "GitHubRepos", bundle: .cherry)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches, id: \.fullName) { repo in row(repo) }
                    }
                }
                .frame(minHeight: 120, maxHeight: 320)
            }
        }
    }

    private var tryAgain: some View {
        Button(action: reload) {
            Text("Try again", tableName: "GitHubRepos", bundle: .cherry)
        }
    }

    private func row(_ repo: GitHubRepo) -> some View {
        let checked = Binding(
            get: { selection.contains { $0.fullName == repo.fullName } },
            set: { on in
                selection.removeAll { $0.fullName == repo.fullName }
                if on { selection.append(repo) }
            }
        )
        return Toggle(isOn: checked) {
            HStack {
                Text(verbatim: repo.fullName)
                if repo.isArchived {
                    Text("Archived", tableName: "GitHubRepos", bundle: .cherry).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 5)
    }
}
