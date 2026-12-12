import CherryCore
import Foundation
import Observation

/// The iPad's link to the Mac: URL in UserDefaults, token in the Keychain, and the last `RemoteAgent.check()` result.
/// One check runs at a time. Disconnect or a newer check cancels it, and a cancelled check changes neither state nor storage.
@MainActor @Observable
final class Connection {
    private static let urlKey = "agentURL"

    private(set) var savedURL: URL?
    private(set) var message: ConnectionMessage?
    private(set) var isChecking = false
    /// Whether the Keychain held a token when last looked at: on launch, after a save and after Disconnect.
    private var hasToken = false

    /// Bumped by every new check and by Disconnect; a check whose number is no longer current drops its result.
    private var generation = 0
    private var running: Task<Void, Never>?

    var isConnected: Bool { message?.connected == true }

    /// A pairing counts as saved only when both the URL and the Keychain token are there.
    var hasSavedPairing: Bool { savedURL != nil && hasToken }

    init() {
        savedURL = UserDefaults.standard.string(forKey: Self.urlKey).flatMap(URL.init(string:))
        hasToken = Keychain.readToken() != nil
    }

    /// Decodes the pasted pairing string, checks the Mac, and keeps the URL and token only when the Mac took the token and
    /// the Keychain saved it.
    func connect(pairing text: String) {
        guard let pair = Pairing.decode(text) else { cancelRunning(); message = .invalidPairing; return }
        start(url: pair.url, token: pair.token, save: true)
    }

    /// One agent per pairing, so the board's requests share one URLSession. A new pairing or Disconnect frees the old one.
    private var client: (url: URL, token: String, agent: RemoteAgent)?

    /// The saved pairing as an agent to send requests to, or nil when there is none.
    func agent() -> RemoteAgent? {
        guard let url = savedURL, let token = Keychain.readToken() else { dropClient(); return nil }
        if let client, client.url == url, client.token == token { return client.agent }
        dropClient()
        guard let agent = RemoteAgent(base: url, token: token) else { return nil }
        client = (url, token, agent)
        return agent
    }

    private func dropClient() {
        client?.agent.invalidate()
        client = nil
    }

    /// Checks the saved pairing, if there is one: on launch and from Try again.
    func checkSaved() {
        guard let url = savedURL, let token = Keychain.readToken() else { return }
        start(url: url, token: token, save: false)
    }

    /// Cancels any check, then clears the token from the Keychain and the URL from UserDefaults. If the Keychain refuses,
    /// the iPad stays paired and says so.
    func disconnect() {
        cancelRunning()
        guard Keychain.deleteToken() else { message = .forgetFailed; return }
        hasToken = false
        dropClient()
        UserDefaults.standard.removeObject(forKey: Self.urlKey)
        savedURL = nil
        message = nil
    }

    private func cancelRunning() {
        generation += 1
        running?.cancel()
        running = nil
        isChecking = false
    }

    private func start(url: URL, token: String, save: Bool) {
        cancelRunning()
        guard let agent = RemoteAgent(base: url, token: token) else { message = .invalidPairing; return }
        let mine = generation
        isChecking = true
        running = Task {
            let health = await agent.check()
            agent.invalidate() // a check's agent is used once
            guard mine == generation, !Task.isCancelled else { return }
            var result = ConnectionMessage(health)
            if result.connected && save {
                if Keychain.saveToken(token) {
                    hasToken = true
                    UserDefaults.standard.set(url.absoluteString, forKey: Self.urlKey)
                    savedURL = url
                } else {
                    result = .saveFailed
                }
            }
            message = result
            isChecking = false
            running = nil
        }
    }
}
