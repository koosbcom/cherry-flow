import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public let cherryFlowStoreMarker = "cherry-flow-store-v1"
public enum CardStore: Equatable, Sendable { case trello, cherry(socket: String) }
public func cardStore(config: Data) -> CardStore { .cherry(socket: "") }
public struct AgentRequest: Equatable, Sendable { public var method: String, target: String, headers: [String: String], body: Data }
public func agentRoute(_ r: URLRequest) -> AgentRequest? { nil }
public struct CherryWriter: Sendable {
    public init() {}
    public func move(card: String, toList: String) -> URLRequest { URLRequest(url: URL(string: "https://example.com")!) }
    public func create(list: String, name: String, desc: String) -> URLRequest { URLRequest(url: URL(string: "https://example.com")!) }
    public func comment(card: String, text: String) -> URLRequest { URLRequest(url: URL(string: "https://example.com")!) }
}
public func canMove(from: ListKind, to: ListKind) -> Bool { true }
public func listIDs(_ data: Data) -> [ListKind: String] { [:] }
public func taskDraftPrompt(project: String, repo: String, request: String, cards: [String]) -> String { "" }
public func parseTaskDraft(_ reply: String) -> (title: String, desc: String)? { nil }
