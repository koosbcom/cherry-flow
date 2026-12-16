import Foundation

// Per-repo risk settings read together: the owner's lock (auto-merge-locks.json, written by the dispatcher kit),
// config.json's auto-merge default and the pause in risk-state.json. The app only reads these files.

/// Why auto-merge is locked for `repo`, or nil when it is not. Repo names match without case.
public func autoMergeLock(repo: String, locks: AutoMergeLocks) -> String? {
    let key = repo.lowercased()
    return locks.first { $0.key.lowercased() == key }?.value
}

/// config.json's default for `repo`: on when `repos.<repo>.autoMerge` or `mergeOnGreen` is true. Missing or unreadable: off.
public func configAutoMerge(configJSON: Data, repo: String) -> Bool {
    struct C: Decodable { struct R: Decodable { var autoMerge: Bool?; var mergeOnGreen: Bool? }; var repos: [String: R]? }
    guard let c = try? JSONDecoder().decode(C.self, from: configJSON) else { return false }
    let key = repo.lowercased()
    guard let r = (c.repos ?? [:]).first(where: { $0.key.lowercased() == key })?.value else { return false }
    return r.autoMerge == true || r.mergeOnGreen == true
}

/// The pause that still holds for `repo`: one in risk-state.json that started after the last resume.
public func autoMergePause(repo: String, state: RiskState, resumedAt: Date?) -> RiskPause? {
    let key = repo.lowercased()
    let pause = state.pauses.first { $0.key.lowercased() == key }?.value
    return pauseActive(pause, resumedAt: resumedAt) ? pause : nil
}

/// The risk comment is on unless Settings or the override turns it off.
public func riskCommentOn(_ r: RepoSettings?, override: RepoOverride?) -> Bool {
    r?.riskComment ?? override?.riskComment ?? true
}

/// auto-merge-locks.json in the dispatcher folder `dir`. Nil when the file does not exist (or cannot be read).
public func readAutoMergeLocks(dir: URL) -> AutoMergeLocks? {
    guard let data = try? Data(contentsOf: dir.appendingPathComponent("auto-merge-locks.json")) else { return nil }
    return try? riskJSONDecoder().decode(AutoMergeLocks.self, from: data)
}
