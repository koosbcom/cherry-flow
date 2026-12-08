import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One numbered point of a failed review.
public struct Finding: Equatable, Identifiable, Sendable {
    public var id: Int { number }
    public var number: Int
    /// Exactly as the reviewer wrote it, without the number.
    public var text: String
    /// Criteria and tests it names, such as `AC3`, `R10.n` or `T57`.
    public var marks: [String]
    public var file: String?
    public init(number: Int, text: String, marks: [String], file: String?) { self.number = number; self.text = text; self.marks = marks; self.file = file }
}

public func parseFindings(_ review: String) -> [Finding] { [] }

public struct FailedReview: Equatable, Sendable {
    public var findings: [Finding]
    /// How many reviews this task has failed, as far as the comments show.
    public var failures: Int
    /// What also came up before, by finding number.
    public var again: [Int: String]
    /// Why no reply can be made from it, or nil.
    public var problem: String?
    public enum Rest: Sendable { case leaveOut, newTask }
    public func reply(fixing: Set<Int>, rest: Rest) -> String? { nil }
    public func notes(fixing: Set<Int>, rest: Rest) -> [String] { [] }
}

/// `full` is the reviewer's complete text from T3, if it could be read.
public func failedReview(ask: TrelloComment, comments: [TrelloComment], full: String?) -> FailedReview? { nil }

public func t3ThreadRequest(base: URL, token: String, thread: String) -> URLRequest { URLRequest(url: base) }

/// The findings of a finished review, or nil if the thread does not end with exactly one failed verdict.
public func decodeFailedVerdict(_ data: Data) -> String? { nil }
