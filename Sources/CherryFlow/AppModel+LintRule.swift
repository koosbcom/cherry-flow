import CherryCore
import Foundation

// CF-469: where the project's lint rule reacts to Rules… being saved. Left empty here; D12 fills the body.

extension AppModel {
    /// Called after a good save of `project`'s rules, with what the file held before and holds now (nil: no rules).
    func lintRuleChanged(project: String, old: ProjectRules?, new: ProjectRules?) {}
}
