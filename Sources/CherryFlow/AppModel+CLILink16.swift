import CherryCore
import Foundation

// CF-302: at launch the app points ~/Library/Application Support/Cherry Flow/bin/cherry-flow at the CLI inside its bundle,
// so agents reach it by an absolute path that does not depend on PATH. A failure shows in problems.

extension AppModel {
    func installCLILinkAtLaunch() {
        guard !sample else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let binary = Bundle.main.url(forAuxiliaryExecutable: "cherry-flow") else {
            cliLink16 = String(localized: "The cherry-flow command is missing from the app. Rebuild it with scripts/build-app.sh.", table: "AppMessages", bundle: .cherry)
            return
        }
        let path = cherryFlowCLIURL(home: home).path
        do {
            cliLink16 = try installCLILink(bundleBinary: binary, home: home)
                ? nil
                : String(localized: "A file that is not a link is at \(path), so agents may run an old cherry-flow. Move it away and reopen the app.", table: "AppMessages", bundle: .cherry)
        } catch {
            cliLink16 = String(localized: "Could not link the cherry-flow command at \(path): \(error.localizedDescription)", table: "AppMessages", bundle: .cherry)
        }
    }
}
