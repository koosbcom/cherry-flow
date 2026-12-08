import Foundation

/// What the dispatcher's `config.json` says about starting threads.
public struct HelperSetup: Equatable, Sendable {
    public struct Repo: Equatable, Sendable { public var project: String; public var folder: String? }
    public var t3ctl: String
    public var repos: [String: Repo]
}
public func loadHelperSetup(_ config: Data) -> HelperSetup? { nil }

/// The material for one decision.
public struct HelperContext: Sendable {
    public var title: String, link: String, desc: String, ask: String
    public var repo: String, folder: String?, pr: URL?
    public var comments: [TrelloComment], review: String?
    public init(title: String, link: String, desc: String, ask: String, repo: String, folder: String?, pr: URL?, comments: [TrelloComment], review: String?) {
        self.title = title; self.link = link; self.desc = desc; self.ask = ask; self.repo = repo; self.folder = folder; self.pr = pr; self.comments = comments; self.review = review
    }
}
public func helperPrompt(_ c: HelperContext, question: String) -> String { "" }
public func helperFollowUp(_ question: String) -> String { "" }

public func helperStart(_ setup: HelperSetup, repo: String, link: String, promptFile: String) -> [String]? { nil }
public func helperSend(_ setup: HelperSetup, thread: String, promptFile: String) -> [String] { [] }
public func startedThread(_ output: String) -> String? { nil }

public struct HelperTalk: Equatable, Sendable {
    public struct Turn: Equatable, Sendable { public var question: String; public var answer: String? }
    public var turns: [Turn]
    public var working: Bool
    public var problem: String?
    public init(turns: [Turn] = [], working: Bool = false, problem: String? = nil) { self.turns = turns; self.working = working; self.problem = problem }
}
public func decodeTalk(_ data: Data) -> HelperTalk? { nil }

/// Which T3 thread talks about which question.
public struct HelperThreads: Codable, Equatable, Sendable {
    public init() {}
    public func thread(_ d: Decision) -> String? { nil }
    public mutating func set(_ d: Decision, thread: String) {}
    /// Threads whose decision is gone. They are forgotten.
    public mutating func ended(_ open: [Decision]) -> [String] { [] }
}
