import Foundation

/// What the iPad's connect screen says after `RemoteAgent.check()`. Kept here, not in the app, so it is tested on Linux and macOS.
public struct ConnectionMessage: Equatable, Sendable {
    /// True only when the Mac answered and took the token: the app then shows the board.
    public let connected: Bool
    public let text: String

    public init(_ health: RemoteAgent.Health) {
        switch health {
        case .ok:
            self.init(connected: true, text: "Connected to your Mac.")
        case .unauthorized:
            self.init(connected: false, text: "This iPad was removed on the Mac. Pair it again.")
        case .unreachable:
            self.init(connected: false, text: "Your Mac can't be reached. Check Tailscale is on on both devices and the Mac is awake.")
        case .unexpected(let status):
            self.init(connected: false, text: "Your Mac answered with an error (HTTP \(status)). Update Cherry Flow on the Mac and try again.")
        }
    }

    /// The pasted text did not decode with `Pairing.decode`.
    public static let invalidPairing = ConnectionMessage(
        connected: false, text: "That isn't a Cherry Flow pairing string. Copy it again from Settings ▸ iPad on the Mac.")

    private init(connected: Bool, text: String) { self.connected = connected; self.text = text }
}
