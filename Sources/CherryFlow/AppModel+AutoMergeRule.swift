import CherryCore
import Foundation

// CF-469: where the project's auto-merge rule reacts to Rules… being saved. Left empty here; D6 fills the body.

extension AppModel {
    /// Called after a good save of `project`'s rules, with what the file held before and holds now (nil: no rules).
    func autoMergeRuleChanged(project: String, old: ProjectRules?, new: ProjectRules?) {}
}
