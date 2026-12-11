import Foundation
import Testing
@testable import CherryCore

// The iPad's connect screen: what each `RemoteAgent.check()` outcome says (card CF-208). Every sample is invented.

@Suite struct ConnectionTests {
    @Test("C1 ok opens the board") func ok() {
        let m = ConnectionMessage(.ok)
        #expect(m.connected)
        #expect(m.text == "Connected to your Mac.")
    }

    @Test("C2 unauthorized asks to pair again") func unauthorized() {
        let m = ConnectionMessage(.unauthorized)
        #expect(!m.connected)
        #expect(m.text == "This iPad was removed on the Mac. Pair it again.")
    }

    @Test("C3 unreachable names Tailscale and a sleeping Mac") func unreachable() {
        let m = ConnectionMessage(.unreachable)
        #expect(!m.connected)
        #expect(m.text == "Your Mac can't be reached. Check Tailscale is on on both devices and the Mac is awake.")
    }

    @Test("C4 any other status says what came back") func unexpected() {
        let m = ConnectionMessage(.unexpected(500))
        #expect(!m.connected)
        #expect(m.text == "Your Mac answered with an error (HTTP 500). Update Cherry Flow on the Mac and try again.")
    }

    @Test("C5 a string that is not a pairing string") func badPairing() {
        #expect(ConnectionMessage.invalidPairing.text == "That isn't a Cherry Flow pairing string. Copy it again from Settings ▸ iPad on the Mac.")
        #expect(!ConnectionMessage.invalidPairing.connected)
    }

    @Test("C6 the token could not be saved: nothing is kept, try again") func saveFailed() {
        #expect(ConnectionMessage.saveFailed.text == "Your Mac answered, but this iPad couldn't save the pairing. Nothing was changed. Try again.")
        #expect(!ConnectionMessage.saveFailed.connected)
    }

    @Test("C7 the token could not be removed: still paired") func forgetFailed() {
        #expect(ConnectionMessage.forgetFailed.text == "This iPad couldn't remove the pairing. It is still paired. Try Disconnect again.")
        #expect(!ConnectionMessage.forgetFailed.connected)
    }

    @Test("C8 only a removed iPad needs a new pairing string") func needsNewPairing() {
        #expect(ConnectionMessage(.unauthorized).needsNewPairing)
        #expect(ConnectionMessage.invalidPairing.needsNewPairing)
        #expect(!ConnectionMessage(.unreachable).needsNewPairing)
        #expect(!ConnectionMessage(.unexpected(502)).needsNewPairing)
        #expect(!ConnectionMessage(.ok).needsNewPairing)
    }
}
