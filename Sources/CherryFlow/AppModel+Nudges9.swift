import Foundation
import CherryCore

// Step 9, part 4: nudges about what waits for Sergio, and upkeep. Stubs until part 4 fills them.
extension AppModel {
    /// Called every tick: notifies what `nudgesDue` returns and records it in `nudgeBook`.
    func checkNudges() {}

    /// Settings ▸ Advanced ▸ Check: t3ctl, graphify, git, gh, node — version or problem, into `toolCheck`.
    func checkTools() async {}

    /// Removes feature-files/ drafts older than `upkeep.featureFilesDays` for features created or dropped.
    func cleanFeatureFiles() {}
}
