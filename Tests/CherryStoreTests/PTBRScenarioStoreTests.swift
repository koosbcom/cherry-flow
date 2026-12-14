import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-229 S4, on the store: the planner's pt-BR cards are created the way the app creates them, and an English card already on
// the board is the same bytes afterwards. The vault half of S4 is in CherryCoreTests/PTBRScenarioTests.swift.

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private final class Clock: @unchecked Sendable { var t = noon; func tick() -> Date { t += 1; return t } }

/// A card's stored description, read from the board as the app reads it.
private func desc(_ s: Store, _ id: String) throws -> String? {
    let all = try JSONSerialization.jsonObject(with: s.lists()) as? [[String: Any]] ?? []
    return all.flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.first { $0["id"] as? String == id }?["desc"] as? String
}

/// An English card made before languages, as it sits on the board.
private let englishDesc = """
Topic: Saved cart
Type: build
Repo: acme/shop-api · Path: Sources/Cart · Spec: none
Depends on: none
Needs access: none

## Goal
Carts survive a restart.

## Acceptance criteria
- `swift test` passes with a test that restarts the server.
"""

@Suite struct PTBRScenarioStoreTests {
    @Test("S4 store: the pt-BR plan's cards are created with his prose, and the English card on the board keeps its bytes")
    func s4Store() throws {
        let s = try Store(path: ":memory:", now: Clock().tick)
        let english = try JSONEncoder().encode(englishDesc)
        _ = try s.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-back","name":"Backlog","pos":0},{"id":"l-todo","name":"To Do","pos":1},{"id":"l-ready","name":"Ready","pos":2}],
         "cards":[{"id":"\(String(format: "%08x", Int(noon.timeIntervalSince1970 - 5_400)))aaaaaaaaaaaaaaaa","shortLink":"Aaaa1111","name":"[Shop] Save the cart","desc":\(String(decoding: english, as: UTF8.self)),"idList":"l-ready","pos":1}]}
        """.utf8), actions: Data("[]".utf8))
        let before = try s.card("CF-1")

        // The planner fixture names the existing card CF-12; on this board it is CF-1.
        let reply = try String(contentsOf: root.appendingPathComponent("Tests/CherryCoreTests/Fixtures/ptbr/planner-reply.txt"), encoding: .utf8)
            .replacingOccurrences(of: "CF-12", with: "CF-1")
        guard case .success(.plan(let plan)) = parseFeatureReply(reply, expecting: FeatureReplyKind.plan) else {
            Issue.record("the pt-BR plan did not parse"); return
        }
        let byRef = Dictionary(uniqueKeysWithValues: plan.cards.map { ($0.ref, $0) })
        let made = try s.createFeature(orderForCreation(plan).compactMap { byRef[$0] }.map { NewFeatureCard(ref: $0.ref, title: $0.title, desc: $0.desc, list: .toDo) }, by: .user)
        #expect(made.count == plan.cards.count)

        #expect(try s.card("CF-1") == before)
        #expect(try desc(s, "CF-1").map { Array($0.utf8) } == Array(englishDesc.utf8))

        let goals = ["D1": "O carrinho sobrevive a um reinício do app.", "D2": "O app mostra o carrinho que o servidor guardou.",
                     "D3": "Cada cenário vira um teste de ponta a ponta.", "D4": "O carrinho salvo chega à produção."]
        for (ref, goal) in goals {
            let id = try #require(made[ref])
            let text = try #require(try desc(s, id))
            #expect(text.contains("## Goal\n\(goal)\n"), "\(ref)")
            #expect(topic(desc: text, labels: []) == "Carrinhos salvos" && !text.contains("{{"), "\(ref)")
        }
        let d2 = try #require(made["D2"])
        #expect(dependencies(try desc(s, d2) ?? "") == [made["D1"]!, "CF-1"])
    }
}
