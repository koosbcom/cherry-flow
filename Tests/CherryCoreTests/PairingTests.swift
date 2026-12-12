import Foundation
import Testing
@testable import CherryCore

// Per-device bearer tokens for CherryAgent (spec: specs/step-3b-agent.md). Every sample is invented.

@Suite struct PairingTests {
    let url = URL(string: "https://example-mac.example-tailnet.ts.net")!
    let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"

    @Test("P5 a pairing string round-trips") func roundTrip() throws {
        let text = Pairing.encode(url: url, token: token)
        #expect(text.hasPrefix("cherryflow-pair:v1:"))
        let tail = text.dropFirst("cherryflow-pair:v1:".count)
        #expect(tail.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) // base64url, no padding
        let back = try #require(Pairing.decode(text))
        #expect(back.url == url && back.token == token)
        #expect(Pairing.decode("  \(text)\n")?.token == token) // pasted with a stray newline
    }

    @Test("P6 http, garbage and the wrong version decode to nil") func refused() throws {
        #expect(Pairing.decode(Pairing.encode(url: URL(string: "http://example-mac.example-tailnet.ts.net")!, token: token)) == nil)
        #expect(Pairing.decode(Pairing.encode(url: URL(string: "https://")!, token: token)) == nil)
        #expect(Pairing.decode(Pairing.encode(url: url, token: "")) == nil)
        #expect(Pairing.decode("") == nil)
        #expect(Pairing.decode("hello") == nil)
        #expect(Pairing.decode("cherryflow-pair:v1:") == nil)
        #expect(Pairing.decode("cherryflow-pair:v1:!!!not base64!!!") == nil)
        #expect(Pairing.decode("cherryflow-pair:v1:" + base64URL(Data("[1,2]".utf8))) == nil)
        let v2 = Pairing.encode(url: url, token: token).replacingOccurrences(of: ":v1:", with: ":v2:")
        #expect(Pairing.decode(v2) == nil)
    }

    @Test("P7 base64url has no padding and decodes back") func base64url() throws {
        for n in 0..<40 {
            let data = Data((0..<n).map { UInt8(($0 * 37 + n) & 0xff) })
            let text = base64URL(data)
            #expect(!text.contains("=") && !text.contains("+") && !text.contains("/"))
            #expect(base64URLDecode(text) == data)
        }
    }
}
