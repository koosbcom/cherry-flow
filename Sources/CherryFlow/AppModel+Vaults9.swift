import AppKit
import Foundation
import CherryCore

// Step 9, part 1: where each project's vault lives, folder checks, move and adopt. The file work and the pause around it
// are VaultSync.relocate (CherryCore); this side saves the folder, follows a folder renamed in Finder, and knows Obsidian.
extension AppModel {
    /// Folders set in Settings, by project. Projects not here use ~/Documents/Cherry Flow Vaults/<project>.
    /// A folder renamed or moved in Finder is followed through its bookmark, and the new path is saved.
    func vaultFolders() -> [String: URL] {
        var out: [String: URL] = [:]
        for (project, s) in step9ByProject {
            guard let path = s.vaultPath else { continue }
            var url = URL(fileURLWithPath: path, isDirectory: true)
            #if os(macOS)
            if vaultMoves[project] == nil, !FileManager.default.fileExists(atPath: path), let moved = followBookmark(s.vaultBookmark), moved.path != path {
                url = moved
                // Saved after this read, not during it: Settings may be drawing.
                Task { @MainActor in
                    var n = self.step9(project)
                    guard n.vaultPath == path else { return }
                    n.vaultPath = moved.path; n.vaultBookmark = vaultBookmark(moved) ?? n.vaultBookmark
                    self.saveVaultFolder(project, n)
                }
            }
            #endif
            out[project] = url
        }
        return out
    }

    /// The folder a project's vault is in now.
    func vaultFolder(_ project: String) -> URL {
        vaultFolders()[project] ?? AppModel.vaultRoot.appendingPathComponent(vaultFileName(project), isDirectory: true)
    }

    /// What is wrong with `url` as the project's vault for `mode`. Empty: fine.
    func checkVaultFolder(project: String, url: URL, mode: VaultRelocation) -> [VaultFolderProblem] {
        let current = vaultFolder(project), runner = AppModel.vaultRunner
        let others = knownProjects.filter { $0 != project }.map(vaultFolder)
        var out = vaultFolderProblems(url, current: current, mode: mode, repo: vaultStatus.first { $0.project == project }?.repo,
                                      remote: vaultOrigin(current, runner: runner), taken: others, runner: runner,
                                      home: FileManager.default.homeDirectoryForCurrentUser)
        #if os(macOS)
        // Desktop & Documents in iCloud: the path looks local, the folder is not. The default root is allowed (decisions).
        let root = AppModel.vaultRoot.standardizedFileURL.path
        if !out.contains(where: { if case .cloudSynced = $0 { true } else { false } }), !(url.standardizedFileURL.path + "/").hasPrefix(root + "/") {
            var near = url.standardizedFileURL
            while !FileManager.default.fileExists(atPath: near.path) && near.path != "/" { near = near.deletingLastPathComponent() }
            if (try? near.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true { out.insert(.cloudSynced("iCloud Drive (Desktop & Documents)"), at: 0) }
        }
        #endif
        return out
    }

    /// What stops a move now (Obsidian running, git busy). Empty: go.
    func vaultMoveBlockers(project: String) -> [String] {
        CherryCore.vaultMoveBlockers(vault: vaultFolder(project), obsidianRunning: obsidianRunning, pushing: vaultSync?.isPushing(project) ?? false)
    }

    /// Moves or adopts. Nil when done; else what went wrong, in plain words. Progress goes to `vaultMoves[project]`, and when
    /// done it holds the last line (reopen the vault in Obsidian).
    func relocateVault(project: String, to url: URL, mode: VaultRelocation) async -> String? {
        guard !sample, let sync = vaultSync else { return "The vault sync is not running, so the folder was not changed." }
        let url = url.standardizedFileURL
        let problems = checkVaultFolder(project: project, url: url, mode: mode)
        guard problems.isEmpty else { return problems.map(\.explanation).joined(separator: " ") }
        let finished = Finished()
        vaultMoves[project] = mode == .move ? "Pausing this vault's sync…" : "Checking the folder…"
        // Lines arrive from the file work off the main actor; any that come after the end are dropped.
        let progress: @Sendable (String) -> Void = { line in Task { @MainActor in if !finished.done { self.vaultMoves[project] = line } } }
        do {
            let notes = try await sync.relocate(project, to: url, mode: mode, obsidianRunning: mode == .move && obsidianRunning, progress: progress)
            var s = step9(project)
            s.vaultPath = url.path
            #if os(macOS)
            s.vaultBookmark = vaultBookmark(url)
            #endif
            saveVaultFolder(project, s)
            await sync.configure(folders: vaultFolders(), settings: appSettings.vaultSync)
            vaultStatus = await sync.status()
            finished.done = true
            let reopen = "If Obsidian had this vault open, reopen it there with “Open folder as vault” and pick \(url.path)."
            vaultMoves[project] = ([mode == .move ? "Moved to \(url.path)." : "The vault is now \(url.path)."] + notes + [reopen]).joined(separator: " ")
            return nil
        } catch {
            finished.done = true
            vaultMoves[project] = nil
            return "\(error)"
        }
    }

    /// True while Obsidian runs: a vault must not move under it.
    var obsidianRunning: Bool { NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "md.obsidian" } }

    /// Saves the folder through `setStep9` (which also rewrites dispatcher-overrides.json). If a models problem refuses that
    /// save, the folder is saved anyway: the vault has already moved.
    private func saveVaultFolder(_ project: String, _ s: ProjectStep9) {
        guard !setStep9(project, s).isEmpty else { return }
        var p = projectSettings(project); p.step9 = s
        setProjectSettings(project, p)
        writeOverrides()
    }

    /// Git with Homebrew's folders on PATH (GUI apps get a short one).
    private static var vaultRunner: ProcessRunner {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        return ProcessRunner(environment: env)
    }

    #if os(macOS)
    /// A plain bookmark (the app is not sandboxed, so not security-scoped).
    private func vaultBookmark(_ url: URL) -> Data? { try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) }

    /// Where a bookmarked folder is now, if it still exists.
    private func followBookmark(_ data: Data?) -> URL? {
        guard let data else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url.standardizedFileURL
    }
    #endif
}

/// Set once a relocation has ended, so late progress lines do not overwrite its last line. Main actor only.
private final class Finished: @unchecked Sendable { var done = false }
