import Foundation
import CherryCore

// Step 10: Add project…, the app side. Stubs until part 2 fills them; the UI (part 5) calls these.
extension AppModel {
    /// Starts Add project… for the picked folders: detection, what exists for `name`, the first sheet, the interviewer.
    func startAddProject(name: String, folders: [URL]) async {}

    /// The interviewer's current question, nil while it thinks or once it proposes the sheet.
    var projectQuestion: ProjectQuestion? { nil }

    /// His answer to the current question.
    func answerProjectQuestion(_ text: String) {}

    /// Problems that block locking. Empty: locked, and the checklist is planned.
    func lockProjectSheet(_ sheet: ProjectSheet) -> [String] { [] }

    /// Runs every waiting step it may run without asking; stops at a step that needs his approval.
    func runProjectSetup() async {}

    /// His yes to a step that asks (create a GitHub repo, the first push).
    func approveSetupStep(_ id: String) async {}

    /// Runs one failed step again.
    func retrySetupStep(_ id: String) async {}

    /// Drops the draft. Steps already done stay done (nothing is undone).
    func cancelAddProject() {}

    /// Settings ▸ Projects: the project's added business and repos leave the overrides file; cards, vault and repos stay.
    func stopBuilding(_ project: String) {}
}
