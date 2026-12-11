import Foundation
import Testing
@testable import CherryCore

// CF-207: the Mac's Settings ▸ iPad tab. Finding the Tailscale CLI, reading `tailscale status --json`, the Serve command and the
// pairing string. Every name and token here is invented.

/// A trimmed `tailscale status --json` from a Mac that runs Tailscale with MagicDNS and HTTPS on.
private let runningStatus = """
{
  "Version": "1.90.0",
  "BackendState": "Running",
  "Self": {
    "ID": "n1",
    "HostName": "mac",
    "DNSName": "mac.example.ts.net.",
    "TailscaleIPs": ["100.64.0.1"],
    "Online": true
  },
  "MagicDNSSuffix": "example.ts.net",
  "CurrentTailnet": { "Name": "someone@example.com", "MagicDNSSuffix": "example.ts.net", "MagicDNSEnabled": true },
  "CertDomains": ["mac.example.ts.net"]
}
"""

/// Logged out: no DNS name, no cert domains.
private let stoppedStatus = """
{ "BackendState": "NeedsLogin", "Self": { "DNSName": "" }, "CertDomains": null }
"""

@Suite struct TailscaleSetupTests {
    @Test("CF-207 findCLI: App Store, standalone, both, none")
    func findCLI() {
        let app = TailscaleSetup.appStoreCLI, standalone = TailscaleSetup.standaloneCLI
        #expect(app == "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
        #expect(standalone == "/usr/local/bin/tailscale")
        #expect(TailscaleSetup.findCLI(exists: { $0 == app }) == .found(app))
        #expect(TailscaleSetup.findCLI(exists: { $0 == standalone }) == .found(standalone))
        #expect(TailscaleSetup.findCLI(exists: { _ in true }) == .both)
        #expect(TailscaleSetup.findCLI(exists: { _ in false }) == .none)
        #expect(TailscaleSetup.findCLI(exists: { _ in true }).path == nil)
        #expect(TailscaleSetup.findCLI(exists: { $0 == app }).path == app)
    }

    @Test("CF-207 parseStatus reads the DNS name without the dot and the cert domains")
    func parseStatus() throws {
        let s = try #require(TailscaleSetup.parseStatus(Data(runningStatus.utf8)))
        #expect(s.running)
        #expect(s.dnsName == "mac.example.ts.net")
        #expect(s.magicDNS)
        #expect(s.certDomains == ["mac.example.ts.net"])
        #expect(s.serveURL == URL(string: "https://mac.example.ts.net"))
    }

    @Test("CF-207 parseStatus: logged out, and not JSON")
    func parseStatusStopped() throws {
        let s = try #require(TailscaleSetup.parseStatus(Data(stoppedStatus.utf8)))
        #expect(!s.running)
        #expect(s.dnsName == "")
        #expect(!s.magicDNS)
        #expect(s.certDomains.isEmpty)
        #expect(s.serveURL == nil)
        #expect(TailscaleSetup.parseStatus(Data("tailscale is not running".utf8)) == nil)
    }

    @Test("CF-207 serveArguments and the stop arguments")
    func serveArguments() {
        #expect(TailscaleSetup.serveArguments(port: 47821) == ["serve", "--bg", "--https=443", "http://127.0.0.1:47821"])
        #expect(TailscaleSetup.stopArguments == ["serve", "--https=443", "off"])
        #expect(TailscaleSetup.remotePortLine(port: 47821) == "--remote-port 47821")
    }

    @Test("CF-207 the pairing string decodes to the Serve URL and the token")
    func pairingString() throws {
        let s = try #require(TailscaleSetup.parseStatus(Data(runningStatus.utf8)))
        let text = try #require(TailscaleSetup.pairingString(status: s, token: "tok-invented-123"))
        let back = try #require(Pairing.decode(text))
        #expect(back.url == URL(string: "https://mac.example.ts.net"))
        #expect(back.token == "tok-invented-123")
        // No cert domain means no HTTPS address, so nothing to pair with.
        let stopped = try #require(TailscaleSetup.parseStatus(Data(stoppedStatus.utf8)))
        #expect(TailscaleSetup.pairingString(status: stopped, token: "tok-invented-123") == nil)
    }

    @Test("CF-207 port parsing for the remote port field")
    func port() {
        #expect(TailscaleSetup.port("47821") == 47821)
        #expect(TailscaleSetup.port(" 8080 ") == 8080)
        #expect(TailscaleSetup.port("0") == nil)
        #expect(TailscaleSetup.port("70000") == nil)
        #expect(TailscaleSetup.port("abc") == nil)
    }
}
