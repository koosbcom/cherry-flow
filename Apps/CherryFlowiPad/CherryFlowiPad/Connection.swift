import CherryCore
import Foundation
import Observation

/// The iPad's link to the Mac: URL in UserDefaults, token in the Keychain, and the last `RemoteAgent.check()` result.
@MainActor @Observable
final class Connection {
    private static let urlKey = "agentURL"

    private(set) var savedURL: URL?
    private(set) var message: ConnectionMessage?
    private(set) var isChecking = false

    var isConnected: Bool { message?.connected == true }

    init() {
        savedURL = UserDefaults.standard.string(forKey: Self.urlKey).flatMap(URL.init(string:))
    }

    /// Decodes the pasted pairing string, checks the Mac, and keeps the URL and token only when the Mac took the token.
    func connect(pairing text: String) async {
        guard let pair = Pairing.decode(text) else { message = .invalidPairing; return }
        let result = await check(url: pair.url, token: pair.token)
        if result.connected {
            Keychain.saveToken(pair.token)
            UserDefaults.standard.set(pair.url.absoluteString, forKey: Self.urlKey)
            savedURL = pair.url
        }
        message = result
    }

    /// On launch: checks the saved pairing, if there is one.
    func checkSaved() async {
        guard let url = savedURL, let token = Keychain.readToken() else { return }
        message = await check(url: url, token: token)
    }

    /// Clears the token from the Keychain and the URL from UserDefaults.
    func disconnect() {
        Keychain.deleteToken()
        UserDefaults.standard.removeObject(forKey: Self.urlKey)
        savedURL = nil
        message = nil
    }

    private func check(url: URL, token: String) async -> ConnectionMessage {
        guard let agent = RemoteAgent(base: url, token: token) else { return .invalidPairing }
        isChecking = true
        defer { isChecking = false }
        return ConnectionMessage(await agent.check())
    }
}
