import Foundation
import Testing
@testable import CherryCore

// CF-308: a card in To Do that waits for a credential name shows on the Decisions screen as an access decision, with the
// names that are missing and a button that opens the project's credentials sheet. Names only, never values.

private func task(_ id: String, list: ListKind = .toDo, project: String = "Storefront") -> TaskItem {
    TaskItem(id: id, shortLink: "s-\(id)", url: URL(string: "https://example.com/\(id)")!, project: project, title: "Call the test API",
             topic: nil, list: list, phase: nil, status: "", running: false, stuck: nil, since: nil, lastActivity: nil, repo: "acme/shop", pr: nil)
}

private let desc = """
Topic: Checkout
Type: build
Needs access: API_TESTE

## Goal
Call the test API.
"""

/// The pt-BR value of each Decisions key, read from the catalog the app ships.
private func ptBR() throws -> CoreTextHook {
    let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Decisions.xcstrings")
    let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    let strings = root?["strings"] as? [String: Any] ?? [:]
    var values: [String: String] = [:]
    for (key, entry) in strings {
        let pt = ((entry as? [String: Any])?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any]
        if let value = (pt?["stringUnit"] as? [String: Any])?["value"] as? String { values[key] = value }
    }
    let table = values
    return { key, name in name == "Decisions" ? table[key] ?? key : key }
}

@Suite struct CredentialWaitsTests {
    @Test("T1 decisão aparece") func shows() throws {
        let waits = credentialWaits(tasks: [(task("CF-1"), desc)], index: ["Storefront": ["OTHER_KEY"]])
        let d = try #require(waits.first)
        #expect(waits.count == 1)
        #expect(d.kind == .access)
        #expect(d.question == "This card waits for a credential")
        #expect(d.reason.contains("API_TESTE"))
        #expect(d.card?.id == "CF-1")
        #expect(d.recommended?.action == .openCredentials(project: "Storefront"))
        #expect(d.recommended?.label == "Open credentials")
        #expect(d.recommended?.key == "Open credentials")
    }

    @Test("T2 decisão some") func goes() {
        #expect(credentialWaits(tasks: [(task("CF-1"), desc)], index: ["Storefront": ["API_TESTE"]]).isEmpty)
        // A name saved for another project does not count.
        #expect(credentialWaits(tasks: [(task("CF-1"), desc)], index: ["Other": ["API_TESTE"]]).count == 1)
    }

    @Test("T2 decisão some, read from the index file") func goesFromFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf308-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = CredentialIndex(url: folder.appendingPathComponent("credential-names.json"))
        #expect(credentialWaits(tasks: [(task("CF-1"), desc)], index: index).count == 1) // no file yet: nothing saved
        try index.save(project: "Storefront", names: ["API_TESTE"])
        #expect(credentialWaits(tasks: [(task("CF-1"), desc)], index: index).isEmpty)
    }

    @Test("T3 só To Do") func onlyToDo() {
        for list in [ListKind.ready, .building, .verifying, .needsYou, .done, .backlog] {
            #expect(credentialWaits(tasks: [(task("CF-1", list: list), desc)], index: [:]).isEmpty, "\(list)")
        }
        #expect(credentialWaits(tasks: [(task("CF-2"), "Needs access: none")], index: [:]).isEmpty)
    }

    @Test("T4 sem valores") func noValues() throws {
        let vault = MemoryCredentialVault()
        try vault.save(project: "Storefront", name: "API_OUTRO", value: "s3cr3t-valor-inventado")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf308-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = CredentialIndex(url: folder.appendingPathComponent("credential-names.json"))
        try index.sync(project: "Storefront", vault: vault)
        let waits = credentialWaits(tasks: [(task("CF-1"), "Needs access: API_TESTE, API_OUTRO")], index: index)
        let d = try #require(waits.first)
        #expect(d.reason.contains("API_TESTE") && !d.reason.contains("API_OUTRO"))
        let options = [d.recommended].compactMap { $0 } + d.alternatives
        let text = ([d.question, d.reason] + options.flatMap { [$0.label, $0.detail] }).joined(separator: "\n")
        #expect(!text.contains("s3cr3t-valor-inventado"))
    }

    @Test("T5 pt-BR") func portuguese() throws {
        let hook = try ptBR()
        let d = try #require(withCoreText(hook) { credentialWaits(tasks: [(task("CF-1"), desc)], index: [:]) }.first)
        #expect(d.question == "Este cartão espera uma credencial")
        #expect(d.recommended?.label == "Abrir credenciais")
        #expect(d.recommended?.key == "Open credentials") // the helper's brief names choices in English
        #expect(d.reason.contains("API_TESTE"))
        #expect(d.reason.contains("A fazer") && !d.reason.contains("To Do")) // the column as the board names it in pt-BR
    }

    @Test("F1 a renamed business opens the project CherryAgent's gate reads") func renamed() throws {
        // CherryAgent keeps the stored title; the app is shown the new name.
        let json = Data(#"[{"card":"CF-1","names":["API_TESTE"],"project":"Storefront"}]"#.utf8)
        let waiting = try #require(credentialWaiting(json: json))
        #expect(waiting == [CredentialWait(card: "CF-1", project: "Storefront", names: ["API_TESTE"])])
        let d = try #require(credentialWaits(tasks: [task("CF-1", project: "Shop")], waiting: waiting).first)
        #expect(d.recommended?.action == .openCredentials(project: "Storefront"))
        #expect(d.card?.project == "Shop") // listed under the name shown
        #expect(d.reason.contains("API_TESTE"))
        // Once CherryAgent stops naming it, it goes; a card it names in another list does not show.
        #expect(credentialWaits(tasks: [task("CF-1", project: "Shop")], waiting: []).isEmpty)
        #expect(credentialWaits(tasks: [task("CF-1", list: .building)], waiting: waiting).isEmpty)
        #expect(credentialWaiting(json: Data("nope".utf8)) == nil)
    }

    @Test("F6 the button promises only the credential wait") func promise() throws {
        let d = try #require(credentialWaits(tasks: [(task("CF-1"), desc)], index: [:]).first)
        #expect(d.recommended?.detail == "Saving the missing names lifts the card's wait for a credential.")
    }

    @Test("T6 localização") func localized() throws {
        let view = try sourceLines("Sources/CherryFlow/DecisionsView.swift")
        #expect(unlocalizedLiterals(in: view) == [])
        #expect(untranslatedSentences(in: view, allow: "Decisions") == [])
        let core = try sourceLines("Sources/CherryCore/CredentialWaits.swift")
        #expect(untranslatedSentences(in: core, allow: "Decisions") == [])
    }
}
