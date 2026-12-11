import Foundation
import CherryCore

// Step 9, part 2: which model runs which role. Stubs until part 2 fills them.
extension AppModel {
    /// The pick for an app helper role on a repo's project (project override, else global).
    func appPick(_ role: ModelRole, repo: String?) -> ModelPick? { appSettings.models[role] }

    /// Reads `t3ctl models` into `modelIDs`.
    func readModelIDs() async {}
}
