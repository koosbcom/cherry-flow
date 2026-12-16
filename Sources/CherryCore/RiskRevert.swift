import Foundation

// Spots a merged PR that reverts a PR the dispatcher auto-merged, so auto-merge can pause for the repo.
// Reverts pushed straight to the branch, with no PR, are not seen (an accepted limit).

/// The auto-merged PR that `pr` reverts, and that PR's merge sha, or nil.
/// `autoMerges` are risk-log lines; only `merged` ones count. A match is, in order:
/// a body line `This reverts commit <sha>` whose sha (7+ hex chars) is a prefix of a merge sha;
/// a body `Reverts <owner/repo>#<n>` naming an auto-merged PR; or the title `Revert "<title of an auto-merged PR>"`.
public func isRevertOf(_ pr: MergedPR, autoMerges: [RiskLogLine]) -> (pr: Int, sha: String)? {
    let merges = autoMerges.filter { $0.decision == .merged && $0.pr != pr.number }
    guard !merges.isEmpty else { return nil }
    let body = pr.body as NSString
    let whole = NSRange(location: 0, length: body.length)

    for m in revertCommitPattern.matches(in: pr.body, range: whole) {
        let sha = body.substring(with: m.range(at: 1)).lowercased()
        if let hit = merges.last(where: { ($0.mergeSha?.lowercased()).map { $0.hasPrefix(sha) } ?? false }) {
            return (hit.pr, hit.mergeSha ?? "")
        }
    }

    for m in revertsPRPattern.matches(in: pr.body, range: whole) {
        let repo = body.substring(with: m.range(at: 1)).lowercased()
        guard let n = Int(body.substring(with: m.range(at: 2))) else { continue }
        if let hit = merges.last(where: { $0.pr == n && $0.repo.lowercased() == repo }) {
            return (hit.pr, hit.mergeSha ?? "")
        }
    }

    let title = pr.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if title.hasPrefix("Revert \""), title.hasSuffix("\""), title.count > "Revert \"\"".count {
        let reverted = String(title.dropFirst("Revert \"".count).dropLast())
        if let hit = merges.last(where: { $0.title == reverted }) { return (hit.pr, hit.mergeSha ?? "") }
    }
    return nil
}

// A sha shorter than 7 characters is too likely to match by chance.
private let revertCommitPattern = try! NSRegularExpression(pattern: #"This reverts commit ([0-9a-fA-F]{7,40})\b"#)
private let revertsPRPattern = try! NSRegularExpression(pattern: #"Reverts ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)\b"#)
