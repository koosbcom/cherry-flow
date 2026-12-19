import CherryCore
import Foundation

// CF-328: after the single PR's link is saved, the same per-repo queue refreshes its risk comment. riskRefresh in refresh
// mode with kind single posts or edits the comment and never merges; the production rollout keeps the merge.

/// How many times a rate-limited comment is tried before the problem is shown.
private let singlePRRiskTries = 3

/// Deliverable id to the risk-comment problem this file put in `jobProblems`, so a later success clears only its own.
@MainActor private var singlePRRiskShown: [String: String] = [:]

extension AppModel {
    /// Refreshes the risk comment on the single PR at `url`. Skipped when the repo's risk comment is off in Settings.
    /// A failure becomes a warning in `jobProblems`; the saved link is never touched.
    func refreshSinglePRRisk(repo: String, url: URL) {
        guard !sample, riskCommentOn(appSettings.repos[repo], override: nil) else { return }
        let sync = singlePR14.sync
        let request = singlePRRiskRequest(repo: repo, url: url, dispatcherDir: folder, overridesPath: overridesFile.path,
                                          verifier: singlePRRiskVerifier(settings: appSettings, project: project(of: repo).map { step9($0) }, repo: repo))
        Task {
            var out: RiskOutput?
            for attempt in 1...singlePRRiskTries {
                let got = try? await sync.run(repo: repo) { () async -> RiskOutput in
                    await riskRefresh(request, runner: AppModel.toolRunner, clock: { Date() },
                                      sleep: { try? await Task.sleep(for: .seconds($0)) })
                }
                out = got
                // GitHub limited the rate: wait outside the queue, so other syncs of this repo are not held up.
                guard let got, let wait = singlePRRiskRetryWait(got), attempt < singlePRRiskTries else { break }
                try? await Task.sleep(for: .seconds(wait))
            }
            guard let id = book.deliverables.first(where: { $0.singlePRs[repo] == url })?.id else { return }
            if let problem = singlePRRiskProblem(out) {
                let message = String(localized: "The risk comment on the single PR could not be updated: \(problem)", table: "AppMessages", bundle: .cherry)
                jobProblems[id] = message
                singlePRRiskShown[id] = message
            } else if let old = singlePRRiskShown.removeValue(forKey: id), jobProblems[id] == old {
                jobProblems[id] = singlePRErrors[id]?.values.sorted().first
            }
        }
    }
}
