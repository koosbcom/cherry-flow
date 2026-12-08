import Foundation
@testable import CherryCore

/// 2026-12-08 12:00:00 UTC. Every sample in these tests is invented.
let noon = Date(timeIntervalSince1970: 1_796_731_200)
func ago(_ minutes: Double) -> Date { noon.addingTimeInterval(-minutes * 60) }
func json(_ s: String) -> Data { Data(s.utf8) }
func card(_ id: String, _ name: String = "[Storefront] A task", desc: String = "", labels: [String] = [], active: Date = noon) -> TrelloCard {
    TrelloCard(id: "id-\(id)", shortLink: id, name: name, desc: desc, labels: labels, lastActivity: active)
}
/// Phase changes of one card: minutes ago, then the phase entered.
func history(_ id: String, _ steps: [(Double, Phase)]) -> [PhaseEvent] { steps.map { PhaseEvent(at: ago($0.0), card: id, to: $0.1) } }
