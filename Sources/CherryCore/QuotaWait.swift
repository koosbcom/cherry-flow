import Foundation

/// The first reset if every provider in the role's chain is out of quota.
public func quotaWait(chain: [ModelPick], depletedUntil: [String: Date], now: Date) -> Date? {
    var earliest: Date?
    for pick in chain {
        guard let reset = depletedUntil[pick.provider], reset > now else { return nil }
        earliest = min(earliest ?? reset, reset)
    }
    return earliest
}

public func quotaWaitText(_ deadline: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .autoupdatingCurrent
    formatter.dateFormat = "HH:mm"
    return coreText("Waiting for quota · resumes at %@", table: "AgentChat", formatter.string(from: deadline))
}
