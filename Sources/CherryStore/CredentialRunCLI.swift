import Foundation
import CherryCore

// `cherry-flow run --card <id> -- <command…>`: finds the card through CherryAgent, decides with `credentialRunPlan` and
// runs the command through a `MaskedSpawner`. It streams output, so it stays out of `runCommand`, which answers at once.

let credentialRunUsage = """
usage: cherry-flow run --card CF-ID -- COMMAND [ARG…]
Runs COMMAND with only the credentials the card's Needs access line asks for, as environment variables, and prints its output with each value shown as ••••.
Limits: any code that receives a value can reveal it in a changed form, because masking covers only direct, ordinary printing.
Limits: nothing stops the command from sending a value to any host.
"""

/// Runs `cherry-flow run`. Exit codes: the command's own, 1 when CherryAgent or the card can't be reached, 2 for wrong
/// use, 3 when the card may not have the credentials now, 4 when the Keychain or the names index failed. On a refusal
/// nothing runs. Every message goes through `SecretMasker.mask` with the granted values.
public func runCredentialCommand(_ args: [String], call: AgentCall, vault: CredentialVault, index: CredentialIndex, baseEnv: [String: String],
                                 spawner: MaskedSpawner, stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void) -> Int32 {
    func say(_ text: String, secrets: [String] = []) { stderr(Data((SecretMasker.mask(text, secrets: secrets) + "\n").utf8)) }
    guard args.first == "run", let dashes = args.firstIndex(of: "--") else { say(credentialRunUsage); return 2 }
    let options = Array(args[1..<dashes]), command = Array(args[(dashes + 1)...])
    guard options.count == 2, options[0] == "--card", !options[1].isEmpty, !command.isEmpty else { say(credentialRunUsage); return 2 }
    let cardID = options[1]

    guard let cardReply = call("GET", "/1/cards/\(Tools.escape(cardID))", nil) else { say(notRunning); return 1 }
    // The card route only turns an alias into the CF id; the list, title and contract that decide come from one board read.
    guard cardReply.status == 200, let id = (try? JSONSerialization.jsonObject(with: cardReply.data) as? [String: Any])?["id"] as? String else {
        let error = (try? JSONSerialization.jsonObject(with: cardReply.data) as? [String: Any])?["error"] as? String
        say(error ?? "Cherry Flow did not send card \(cardID) (HTTP \(cardReply.status)). Nothing ran.")
        return 1
    }
    guard let listsReply = call("GET", "/1/boards/cherryflow/lists", nil) else { say(notRunning); return 1 }
    let lists = listsReply.status == 200 ? (try? JSONSerialization.jsonObject(with: listsReply.data) as? [[String: Any]]) ?? [] : []
    let found = lists.lazy.compactMap { list -> (list: String, card: [String: Any])? in
        guard let name = list["name"] as? String, let card = (list["cards"] as? [[String: Any]])?.first(where: { $0["id"] as? String == id }) else { return nil }
        return (name, card)
    }.first
    guard let found, let title = found.card["name"] as? String, let desc = found.card["desc"] as? String else {
        say("Cherry Flow did not send the contract of \(id) (HTTP \(listsReply.status)). Nothing ran.")
        return 1
    }
    let list = found.list

    switch credentialRunPlan(card: desc, list: list, project: parseTitle(title).project, vault: vault, index: index, baseEnv: baseEnv) {
    case .refuse(let code, let message):
        say(message)
        return code
    case .run(let env, let secrets):
        // Escaping, not withoutActuallyEscaping: the spawner's reader threads may still hold the sinks a moment after it returns.
        return spawner.spawn(command, env: env, secrets: secrets, stdout: stdout, stderr: stderr)
    }
}

/// Where `cherry-flow run` reads the card and the names index, and whether it may read the Keychain.
public struct CredentialRunSource: Equatable, Sendable {
    public var socket: String
    public var index: URL
    /// False when the caller named the socket: then no value is read, so a CherryAgent the caller picked can never get one out.
    public var keychain: Bool
    /// With a caller's socket, the account's own names index: its names leave the environment too, whatever the caller's index says.
    public var accountIndex: URL?
}

/// The account's own CherryAgent and support folder, with the Keychain. With `CHERRY_FLOW_SOCKET` set (tests, CF-309), that
/// socket and the index under the caller's `HOME`, with no Keychain: every card that asks for a name is refused as not saved,
/// and a card that asks for none runs as usual.
public func credentialRunSource(env: [String: String], ownerHome: URL) -> CredentialRunSource {
    let own = credentialIndexURL(home: ownerHome)
    if let socket = env["CHERRY_FLOW_SOCKET"], !socket.isEmpty {
        let home = env["HOME"].map { URL(fileURLWithPath: $0) } ?? ownerHome
        return CredentialRunSource(socket: socket, index: credentialIndexURL(home: home), keychain: false, accountIndex: own)
    }
    return CredentialRunSource(socket: ownerHome.appendingPathComponent("Library/Application Support/Cherry Flow/agent.sock").path,
                               index: own, keychain: true, accountIndex: nil)
}

/// The environment `run` starts from: `env` without every name the account's own index holds, when the source has one. Nil
/// when that index exists and cannot be read: then nothing runs, as when the run's own index cannot be read.
public func credentialRunEnv(_ env: [String: String], source: CredentialRunSource) -> [String: String]? {
    guard let url = source.accountIndex else { return env }
    guard let known = try? CredentialIndex(url: url).load() else { return nil }
    var clean = env
    for name in known.values.joined() { clean[name] = nil }
    return clean
}
