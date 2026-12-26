/// Whether the waves and cards of a proposed plan show, after a change to what is being edited or created.
/// The list starts collapsed. A card in the side panel or a running Create opens it: the board must be on screen for the
/// editor's card to be selected and for the cards to fly from their frames. Once open it stays open until the person folds it.
public func planListExpanded(was: Bool, editing: String?, creating: Bool) -> Bool {
    was || editing != nil || creating
}

/// The counts on the folded row: how many waves and cards the plan has, and how many problems the check found.
public func planListSummary(_ plan: FeaturePlan, problems: Int) -> (waves: Int, cards: Int, problems: Int) {
    let groups = waves(plan)
    return (groups.count, groups.reduce(0) { $0 + $1.count }, problems)
}

/// Which open draft has its plan list unfolded. It belongs to the plan screen, not to the folded row, so it outlives the
/// review giving way to the checklist while the planner revises or the estimate runs again. It is tied to a draft id, so
/// opening another plan starts folded, whatever the last one showed. Never saved.
public struct PlanListState: Equatable, Sendable {
    public private(set) var openFor: String?
    public init() {}

    public func expanded(_ draft: String) -> Bool { openFor == draft }

    /// A plan was opened or another draft took its place: folded, unless that draft opens straight on one of its cards.
    public mutating func show(_ draft: String, focus: String?) {
        openFor = planListExpanded(was: false, editing: focus, creating: false) ? draft : nil
    }

    /// The card being edited or Create changed on the draft shown.
    public mutating func update(_ draft: String, editing: String?, creating: Bool) {
        openFor = planListExpanded(was: expanded(draft), editing: editing, creating: creating) ? draft : nil
    }

    /// The person clicked the row.
    public mutating func set(_ draft: String, expanded: Bool) { openFor = expanded ? draft : nil }
}
