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
