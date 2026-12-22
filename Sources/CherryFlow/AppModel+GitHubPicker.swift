import CherryCore
import Foundation
import Observation

@MainActor @Observable final class GitHubPickerState {
    private(set) var result: GitHubRepoListResult?
    private(set) var notices: [String] = []
    private var request = UUID()

    func load(sample: Bool) async {
        let id = UUID()
        request = id
        result = nil
        notices = []
        guard !sample else {
            result = .repos([])
            return
        }
        let loaded = await Task.detached {
            var notices: [String] = []
            let result = loadGitHubRepos(tools: ToolPaths()) { notices = $0 }
            return (result, notices)
        }.value
        guard !Task.isCancelled, request == id else { return }
        (result, notices) = loaded
    }
}
