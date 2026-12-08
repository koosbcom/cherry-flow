import Foundation

public func parseTitle(_ raw: String) -> (project: String, title: String) { ("", "") }
public func topic(desc: String, labels: [String]) -> String? { nil }
/// Short links on the `Depends on:` line, in the format the dispatcher understands.
public func dependencies(_ desc: String) -> [String] { [] }

/// Palette index per topic, stable between launches.
public struct TopicColors: Codable, Equatable, Sendable {
    public static let count = 7
    var assigned: [String: [String]] = [:]
    public init() {}
    public mutating func color(project: String, topic: String) -> Int { 0 }
}
