import Foundation
import Testing
@testable import CherryCore

// A To Do card says which card holds it, and the chat agent's card file names the one to fix. Every sample is invented.
@Suite struct WaitingOnTests {
    private func cf(_ n: Int, dependsOn: Int? = nil) -> TrelloCard {
        TrelloCard(id: "CF-\(n)", shortLink: "short\(n)", name: "[Storefront] Task \(n)",
                   desc: "Repo: acme/shop\nDepends on: \(dependsOn.map { "D1 CF-\($0)" } ?? "none")", labels: [], lastActivity: noon)
    }

    private func board(_ lists: [ListKind: [TrelloCard]], _ states: [String: CardState] = [:]) -> [String: TaskItem] {
        var data = DispatcherData()
        data.cards = states
        let s = buildSnapshot(trello: lists.map { TrelloList(name: $0.key.rawValue, cards: $0.value) }, dispatcher: data, t3: nil, now: noon)
        return Dictionary(uniqueKeysWithValues: s.tasks.map { ($0.id, $0) })
    }

    @Test("CF-596 the panel names a card by its CF id, or a Trello card by its short link") func reference() {
        let t = board([.backlog: [cf(7)], .done: [cf(8)]])
        #expect(t["CF-7"]?.reference == "CF-7")
        #expect(t["CF-8"]?.reference == "CF-8")
        let trello = buildSnapshot(trello: [TrelloList(name: ListKind.toDo.rawValue, cards: [TrelloCard(id: "5f0a1b2c", shortLink: "AbCd1234", name: "No topic", desc: "", labels: [], lastActivity: noon)])],
                                   dispatcher: DispatcherData(), t3: nil, now: noon).tasks
        #expect(trello.first?.reference == "AbCd1234")
    }

    @Test("A card behind a running card waits for it by name") func waits() {
        let t = board([.toDo: [cf(3, dependsOn: 2)], .building: [cf(2)]])
        #expect(t["CF-3"]?.status == "Waiting for CF-2")
        #expect(t["CF-3"]?.stuck == nil)
    }

    @Test("Every card behind a parked one is stuck on it, however long the chain", arguments: [ListKind.backlog, .discarded])
    func parked(_ list: ListKind) {
        let t = board([.toDo: [cf(3, dependsOn: 2), cf(2, dependsOn: 1)], list: [cf(1)]])
        #expect(t["CF-2"]?.stuck == "Blocked by CF-1, which is in \(list.rawValue)")
        #expect(t["CF-3"]?.stuck == "Blocked by CF-1, which is in \(list.rawValue)")
    }

    @Test("Finished dependencies hold nothing, and a card nothing holds is getting ready") func free() {
        let done = CardState(shortLink: "short1", phase: .done)
        #expect(board([.toDo: [cf(2, dependsOn: 1)], .done: [cf(1)]])["CF-2"]?.status == "Getting ready")
        #expect(board([.toDo: [cf(2, dependsOn: 1)], .verifying: [cf(1)]], ["CF-1": done])["CF-2"]?.status == "Getting ready")
        #expect(board([.toDo: [cf(2)]])["CF-2"]?.status == "Getting ready")
    }

    @Test("Cards that wait for each other end the walk") func cycle() {
        let t = board([.toDo: [cf(1, dependsOn: 2), cf(2, dependsOn: 1)]])
        #expect(t["CF-1"]?.status == "Waiting for CF-2")
        #expect(t["CF-2"]?.status == "Waiting for CF-1")
    }

    @Test("The status and the reason go through coreText") func localized() {
        withCoreText({ key, table in table == "Shell" ? "PT:" + key : key }) {
            let t = board([.toDo: [cf(4, dependsOn: 3), cf(2, dependsOn: 1)], .building: [cf(3)], .backlog: [cf(1)]])
            #expect(t["CF-4"]?.status == "PT:Waiting for CF-3")
            #expect(t["CF-2"]?.stuck == "PT:Blocked by CF-1, which is in PT:Backlog")
        }
    }

    @Test("The chat agent's card file names what the card waits for and the card to fix") func chatFile() throws {
        let tasks = board([.toDo: [cf(3, dependsOn: 2), cf(2, dependsOn: 1)], .backlog: [cf(1)]])
        let material = chatMaterial(project: "Storefront", projectRepos: ["acme/shop"], tasks: Array(tasks.values), descs: [:], comments: [:], repoFolders: [:],
                                    history: [:], vault: nil, claude: URL(fileURLWithPath: "/bin/claude"), support: URL(fileURLWithPath: "/tmp/s"), selected: nil)
        let files = chatFiles(material)
        #expect(try #require(files["CF-3.md"]).contains("\nWaiting for: CF-2 (To Do)\nBlocked by: CF-1 (Backlog)\n"))
        #expect(try #require(files["CF-1.md"]).contains("Waiting for:") == false)
    }

    @Test("The prompt sends the agent to the blocking card and keeps dependencies in place") func prompt() {
        let material = ChatMaterial(project: "Storefront", cards: [], claude: URL(fileURLWithPath: "/bin/claude"), support: URL(fileURLWithPath: "/tmp/s"))
        let text = chatPrompt(material: material, context: ChatScreenContext(screen: "Board"), filesFolder: URL(fileURLWithPath: "/tmp/f"), question: "Why is it frozen?")
        #expect(text.contains("The card to fix is the one on `Blocked by:`, not the frozen one."))
        #expect(text.contains("Never get a card past its dependencies"))
    }
}
