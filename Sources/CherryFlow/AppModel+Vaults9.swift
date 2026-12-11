import Foundation
import CherryCore

// Step 9, part 1: where each project's vault lives, folder checks, move and adopt. Stubs until part 1 fills them.
extension AppModel {
    /// Folders set in Settings, by project. Projects not here use ~/Documents/Cherry Flow Vaults/<project>.
    func vaultFolders() -> [String: URL] {
        step9ByProject.compactMapValues { $0.vaultPath.map { URL(fileURLWithPath: $0, isDirectory: true) } }
    }

    /// The folder a project's vault is in now.
    func vaultFolder(_ project: String) -> URL {
        vaultFolders()[project] ?? AppModel.vaultRoot.appendingPathComponent(vaultFileName(project), isDirectory: true)
    }

    /// What is wrong with `url` as the project's vault for `mode`. Empty: fine.
    func checkVaultFolder(project: String, url: URL, mode: VaultRelocation) -> [VaultFolderProblem] { [] }

    /// What stops a move now (Obsidian running, git busy). Empty: go.
    func vaultMoveBlockers(project: String) -> [String] { [] }

    /// Moves or adopts. Nil when done; else what went wrong, in plain words. Progress goes to `vaultMoves[project]`.
    func relocateVault(project: String, to url: URL, mode: VaultRelocation) async -> String? { "Not built yet" }
}
