import Foundation

// CF-413: the rules file and the sidebar can spell one project in other capitals (a dispatcher project renamed back to its own
// name keeps its own spelling). The app matches the file to the name the row shows when the card or the sheet opens.

/// The one key spelled in other capitals than `shown`, to move under `shown`. Nil when `shown` is a key already, or when no
/// key or more than one matches.
public func projectRulesKeyToMatch(_ book: ProjectRulesBook, shown: String) -> String? {
    guard book.rules[shown] == nil else { return nil }
    let others = book.rules.keys.filter { sameName($0, shown) }
    return others.count == 1 ? others.first : nil
}

/// Every key a delete of `project` drops: its own and any spelled in other capitals.
public func projectRulesKeysToDrop(_ book: ProjectRulesBook, project: String) -> [String] {
    book.rules.keys.filter { sameName($0, project) }.sorted()
}
