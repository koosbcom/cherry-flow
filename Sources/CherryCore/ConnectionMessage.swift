import Foundation

/// What the iPad's connect screen says after `RemoteAgent.check()`. Kept here, not in the app, so it is tested on Linux and macOS.
public struct ConnectionMessage: Equatable, Sendable {
    /// True only when the Mac answered and took the token: the app then shows the board.
    public let connected: Bool
    public let text: String
    /// True when the saved pairing can never work again, so the screen asks for a new string instead of offering Try again.
    public let needsNewPairing: Bool

    public init(_ health: RemoteAgent.Health) {
        switch health {
        case .ok:
            self.init(connected: true, text: "Connected to your Mac.")
        case .unauthorized:
            self.init(text: "This iPad was removed on the Mac. Pair it again.", needsNewPairing: true)
        case .unreachable:
            self.init(text: "Your Mac can't be reached. Check Tailscale is on on both devices and the Mac is awake.")
        case .unexpected(let status):
            self.init(text: "Your Mac answered with an error (HTTP \(status)). Update Cherry Flow on the Mac and try again.")
        }
    }

    /// The pasted text did not decode with `Pairing.decode`.
    public static let invalidPairing = ConnectionMessage(
        text: "That isn't a Cherry Flow pairing string. Copy it again from Settings ▸ iPad on the Mac.", needsNewPairing: true)

    /// The Mac took the token but the Keychain refused it; the previous pairing, if any, is unchanged.
    public static let saveFailed = ConnectionMessage(
        text: "Your Mac answered, but this iPad couldn't save the pairing. Nothing was changed. Try again.")

    /// Disconnect could not delete the token from the Keychain, so the iPad stays paired.
    public static let forgetFailed = ConnectionMessage(
        text: "This iPad couldn't remove the pairing. It is still paired. Try Disconnect again.")

    private init(connected: Bool = false, text: String, needsNewPairing: Bool = false) {
        self.connected = connected; self.text = text; self.needsNewPairing = needsNewPairing
    }
}
