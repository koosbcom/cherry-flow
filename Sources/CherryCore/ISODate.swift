import Foundation

/// Reads `2026-12-08T11:30:00Z` and `2026-12-08T11:30:00.123Z`, the only forms CherryAgent, T3 and the dispatcher write.
/// Hand-written because the event log has tens of thousands of them.
public func isoDate(_ s: String) -> Date? {
    let b = Array(s.utf8)
    guard b.count >= 20, b.last == UInt8(ascii: "Z"), b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-"), b[10] == UInt8(ascii: "T"), b[13] == UInt8(ascii: ":"), b[16] == UInt8(ascii: ":") else { return nil }
    func number(_ range: Range<Int>) -> Int? {
        var n = 0
        for c in b[range] { guard c >= 48, c <= 57 else { return nil }; n = n * 10 + Int(c - 48) }
        return n
    }
    guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10), let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
          (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61 else { return nil }
    var fraction = 0.0
    if b.count > 20 {
        guard b[19] == UInt8(ascii: "."), let digits = number(20..<min(b.count - 1, 29)) else { return nil }
        fraction = Double(digits) / pow(10, Double(min(b.count - 1, 29) - 20))
    }
    // Days since 1970-01-01 in the Gregorian calendar, counting years from March.
    let y = month <= 2 ? year - 1 : year, era = y / 400, yearOfEra = y - era * 400
    let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let days = era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    return Date(timeIntervalSince1970: Double(days * 86_400 + hour * 3_600 + minute * 60 + second) + fraction)
}
