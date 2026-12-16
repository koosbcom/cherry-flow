import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// risk-log.jsonl is the audit trail of the risk evaluation: one line each time a PR's decision changes,
// and one per merge. Lines carry the head, checks, decision and reasons, never diff text or secrets.

/// Every line of the log that decodes; a broken line (a torn write, a hand edit) is skipped.
/// A missing file reads as an empty log.
public func readRiskLog(_ url: URL) -> [RiskLogLine] {
    guard let data = try? Data(contentsOf: url) else { return [] }
    let decoder = riskJSONDecoder()
    return data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(RiskLogLine.self, from: Data($0)) }
}

/// Appends `line` when its PR's decision changed since that PR's last line, or when it is a merge.
/// Returns whether a line was written. Each line goes out in one `O_APPEND` write, so two writers never interleave.
@discardableResult
public func appendRiskLog(_ line: RiskLogLine, to url: URL) throws -> Bool {
    let repo = line.repo.lowercased()
    if line.decision != .merged,
       let last = readRiskLog(url).last(where: { $0.pr == line.pr && $0.repo.lowercased() == repo }),
       last.decision == line.decision {
        return false
    }
    var data = try riskJSONEncoder().encode(line)
    data.append(UInt8(ascii: "\n"))
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try appendAtomically(data, to: url)
    return true
}

private func appendAtomically(_ data: Data, to url: URL) throws {
    let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    guard written == data.count else { throw POSIXError(written < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO) }
}
