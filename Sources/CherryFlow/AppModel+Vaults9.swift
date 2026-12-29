import AppKit
import Foundation
import CherryCore

// Step 9, part 1: where each project's vault lives, folder checks, move and adopt. The file work and the pause around it
// are VaultSync.relocate (CherryCore); this side saves the folder, notices a folder renamed in Finder, and knows Obsidian.

/// Projects whose vault is being moved or adopted now (their bookmark is not followed meanwhile).
@MainActor private var relocatingNow: Set<String> = []
/// Project → the folder its bookmark points to now, already reported in `vaultMoves`.
@MainActor private var followedReported: [String: String] = [:]

extension AppModel {
    /// Folders set in Settings, by project. Projects not here use ~/Documents/Cherry Flow Vaults/<project>.
    /// A folder renamed or moved in Finder is not followed by itself: `vaultMoves` asks him to choose it in Settings.
    func vaultFolders() -> [String: URL] {
        var out: [String: URL] = [:]
        for (project, s) in step9ByProject {
            guard let path = s.vaultPath else { continue }
            out[project] = URL(fileURLWithPath: path, isDirectory: true)
            #if os(macOS)
            if !relocatingNow.contains(project), !FileManager.default.fileExists(atPath: path), let moved = followBookmark(s.vaultBookmark),
               moved.path != path, followedReported[project] != moved.path {
                followedReported[project] = moved.path
                let note = followNote(project: project, from: path, to: moved)
                // Set after this read, not during it: Settings may be drawing.
                Task { @MainActor in self.vaultMoves[project] = note }
            }
            #endif
        }
        return out
    }

    /// The folder a project's vault is in now.
    func vaultFolder(_ project: String) -> URL {
        vaultFolders()[project] ?? AppModel.vaultRoot.appendingPathComponent(vaultFileName(project), isDirectory: true)
    }

    /// What is wrong with `url` as the project's vault for `mode`. Empty: fine. Reads the disk off the main actor.
    func checkVaultFolder(project: String, url: URL, mode: VaultRelocation) async -> [VaultFolderProblem] {
        let current = vaultFolder(project), runner = AppModel.vaultRunner, home = FileManager.default.homeDirectoryForCurrentUser
        let others = knownProjects.filter { $0 != project }.map(vaultFolder)
        let repo = vaultStatus.first { $0.project == project }?.repo
        let own = AppModel.vaultRoot.appendingPathComponent(vaultFileName(project), isDirectory: true)
        return await Task.detached {
            var out = vaultFolderProblems(url, current: current, mode: mode, repo: repo, remote: vaultOrigin(current, runner: runner), taken: others,
                                          project: project, defaultFolder: own, runner: runner, home: home)
            #if os(macOS)
            // Desktop & Documents in iCloud: the path looks local, the folder is not. The default root is allowed (decisions).
            let root = own.deletingLastPathComponent().standardizedFileURL.path
            if !out.contains(where: { if case .cloudSynced = $0 { true } else { false } }), !(url.standardizedFileURL.path + "/").hasPrefix(root + "/") {
                var near = url.standardizedFileURL
                while !FileManager.default.fileExists(atPath: near.path) && near.path != "/" { near = near.deletingLastPathComponent() }
                if (try? near.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true { out.insert(.cloudSynced("iCloud Drive (Desktop & Documents)"), at: 0) }
            }
            #endif
            return out
        }.value
    }

    /// What stops a move now (Obsidian running, git busy). Empty: go.
    func vaultMoveBlockers(project: String) -> [String] {
        CherryCore.vaultMoveBlockers(vault: vaultFolder(project), obsidianRunning: obsidianRunning, pushing: vaultSync?.isPushing(project) ?? false)
    }

    /// Moves or adopts. Nil when done; else what went wrong, in plain words. Progress goes to `vaultMoves[project]`; when done
    /// it holds the last line (reopen the vault in Obsidian) for a quarter of an hour.
    func relocateVault(project: String, to url: URL, mode: VaultRelocation) async -> String? {
        guard !sample, let sync = vaultSync else { return String(localized: "The vault sync is not running, so the folder was not changed.", table: "Settings", bundle: .cherry) }
        let url = url.standardizedFileURL
        let problems = await checkVaultFolder(project: project, url: url, mode: mode)
        guard problems.isEmpty else { return problems.map(\.explanation).joined(separator: " ") }
        guard relocatingNow.insert(project).inserted else { return String(localized: "This vault is already being moved.", table: "Settings", bundle: .cherry) }
        defer { relocatingNow.remove(project) }
        let finished = Finished()
        vaultMoves[project] = mode == .move ? String(localized: "Pausing this vault's sync…", table: "Settings", bundle: .cherry) : String(localized: "Checking the folder…", table: "Settings", bundle: .cherry)
        // Lines arrive from the file work off the main actor; any that come after the end are dropped.
        let progress: @Sendable (String) -> Void = { line in Task { @MainActor in if !finished.done { self.vaultMoves[project] = line } } }
        // The new folder is saved before the old one is deleted; a failed save puts everything back.
        let persist: @Sendable (URL) async throws -> Void = { new in
            try await MainActor.run {
                var s = self.step9(project)
                s.vaultPath = new.path
                #if os(macOS)
                s.vaultBookmark = self.vaultBookmark(new)
                #endif
                try self.saveVaultFolder(project, s)
            }
        }
        do {
            let notes = try await sync.relocate(project, to: url, mode: mode, obsidianRunning: obsidianRunning, progress: progress, persist: persist)
            await sync.configure(folders: vaultFolders(), settings: appSettings.vaultSync)
            setVaultStatus(await sync.status())
            finished.done = true
            followedReported[project] = nil
            let reopen = String(localized: "If Obsidian had this vault open, reopen it there with “Open folder as vault” and pick \(url.path).", table: "Settings", bundle: .cherry)
            let done = mode == .move ? String(localized: "Moved to \(url.path).", table: "Settings", bundle: .cherry) : String(localized: "The vault is now \(url.path).", table: "Settings", bundle: .cherry)
            let last = ([done] + notes + [reopen]).joined(separator: " ")
            vaultMoves[project] = last
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(15 * 60))
                if self.vaultMoves[project] == last { self.vaultMoves[project] = nil }
            }
            return nil
        } catch {
            finished.done = true
            vaultMoves[project] = nil
            return "\(error)"
        }
    }

    /// True while Obsidian runs: a vault must not move under it.
    var obsidianRunning: Bool { NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "md.obsidian" } }

    /// Writes projects.json with the new folder, throwing when that fails, then saves through `setStep9` (which also rewrites
    /// dispatcher-overrides.json). If a models problem refuses that, the folder is kept anyway: the vault is already there.
    private func saveVaultFolder(_ project: String, _ s: ProjectStep9) throws {
        var book = projectBook, p = projectSettings(project)
        p.step9 = s; book.projects[project] = p
        try FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try JSONEncoder().encode(book).write(to: AppModel.support.appendingPathComponent("projects.json"), options: .atomic)
        if !setStep9(project, s).isEmpty {
            setProjectSettings(project, p)
            writeOverrides()
            settingsProblems = [] // the folder is saved; the model problems belong to another change
        }
    }

    /// Git with the `toolSearchRoots` folders on PATH (GUI apps get a short one).
    private static var vaultRunner: ProcessRunner {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = toolSearchRoots(home: home, path: env["PATH"] ?? "/usr/bin:/bin", includeNpmGlobal: false).joined(separator: ":")
        return ProcessRunner(environment: env)
    }

    /// What to tell him about a vault folder found elsewhere through its bookmark. Nothing is saved until he chooses it.
    private func followNote(project: String, from old: String, to new: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let p = new.standardizedFileURL.path, lib = home.path + "/Library"
        var problem: String?
        if p.contains("/.Trash/") || p.hasSuffix("/.Trash") { problem = String(localized: "in the Trash", table: "Settings", bundle: .cherry) }
        else if let cloud = cloudService(new, home: home) { problem = String(localized: "in \(cloud), which must not hold a vault", table: "Settings", bundle: .cherry) }
        else if p.hasPrefix(lib + "/") { problem = String(localized: "inside ~/Library", table: "Settings", bundle: .cherry) }
        if let problem {
            return String(localized: "The \(project) vault folder is no longer at \(old): it is now \(problem) (\(p)). Its sync is stopped. Move it back, or choose another folder in Settings ▸ Projects.", table: "Settings", bundle: .cherry)
        }
        return String(localized: "The \(project) vault folder is no longer at \(old): it seems to be \(p) now. Its sync is stopped until you choose that folder in Settings ▸ Projects (Adopt).", table: "Settings", bundle: .cherry)
    }

    #if os(macOS)
    /// A plain bookmark (the app is not sandboxed, so not security-scoped).
    fileprivate func vaultBookmark(_ url: URL) -> Data? { try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) }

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
