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

    @Test("CF-207 F1 the standalone app with its CLI launcher is one install, run through the app's executable")
    func standaloneLauncher() {
        let app = TailscaleSetup.appStoreCLI
        #expect(TailscaleSetup.findCLI(exists: { _ in true }, launchesApp: { _ in true }) == .found(app))
        #expect(TailscaleSetup.launcherIntoApp(link: "/Applications/Tailscale.app/Contents/MacOS/Tailscale", script: nil))
        #expect(!TailscaleSetup.launcherIntoApp(link: "/opt/homebrew/Cellar/tailscale/1.90.0/bin/tailscale", script: nil))
        let script = Data("#!/bin/sh\n/Applications/Tailscale.app/Contents/MacOS/Tailscale \"$@\"\n".utf8)
        #expect(TailscaleSetup.launcherIntoApp(link: nil, script: script))
        // A compiled binary is a separate program.
        #expect(!TailscaleSetup.launcherIntoApp(link: nil, script: Data([0xCF, 0xFA, 0xED, 0xFE])))
    }

    @Test("CF-207 F5 a cert domain for another host never becomes the address")
    func mismatchedCertDomain() throws {
        let s = TailscaleSetup.Status(running: true, dnsName: "mac.example.ts.net", magicDNS: true, certDomains: ["other.example.ts.net"])
        #expect(s.serveURL == nil)
        #expect(TailscaleSetup.pairingString(status: s, token: "tok-invented-123") == nil)
    }

    @Test("CF-207 F4 serve status confirms the proxy, and that it stopped")
    func serveStatus() {
        let on = Data(#"{"TCP":{"443":{"HTTPS":true}},"Web":{"mac.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:47821"}}}}}"#.utf8)
        #expect(TailscaleSetup.serveConfigured(on, dnsName: "mac.example.ts.net", port: 47821))
        #expect(!TailscaleSetup.serveConfigured(on, dnsName: "mac.example.ts.net", port: 8080))
        #expect(!TailscaleSetup.serveConfigured(on, dnsName: "other.example.ts.net", port: 47821))
        #expect(!TailscaleSetup.serveConfigured(Data("{}".utf8), dnsName: "mac.example.ts.net", port: 47821))
        #expect(TailscaleSetup.serveStop(on) == .stillOn)
        #expect(TailscaleSetup.serveStop(Data("{}".utf8)) == .stopped)
        #expect(TailscaleSetup.serveStop(Data()) == .stopped)
        #expect(TailscaleSetup.serveStop(Data("not json".utf8)) == .unknown)
    }

    @Test("CF-207 F4 the proxy on a 443 left as plain HTTP is not success")
    func serveOverHTTP() {
        let http = Data(#"{"TCP":{"443":{"HTTP":true}},"Web":{"mac.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:47821"}}}}}"#.utf8)
        #expect(!TailscaleSetup.serveConfigured(http, dnsName: "mac.example.ts.net", port: 47821))
        let noTCP = Data(#"{"Web":{"mac.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:47821"}}}}}"#.utf8)
        #expect(!TailscaleSetup.serveConfigured(noTCP, dnsName: "mac.example.ts.net", port: 47821))
    }

    @Test("CF-207 F12 a foreground serve on 443 is not stopped")
    func foregroundServe() {
        let fg = Data(#"{"Foreground":{"sess1":{"TCP":{"443":{"HTTPS":true}},"Web":{"mac.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:47821"}}}}}}}"#.utf8)
        #expect(TailscaleSetup.serveStop(fg) == .foreground)
        let fgOther = Data(#"{"Foreground":{"sess1":{"TCP":{"8443":{"HTTPS":true}}}}}"#.utf8)
        #expect(TailscaleSetup.serveStop(fgOther) == .stopped)
        let tcpOnly = Data(#"{"TCP":{"443":{"HTTPS":true}}}"#.utf8)
        #expect(TailscaleSetup.serveStop(tcpOnly) == .stillOn)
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

    @Test("CF-207 F4 HTTPS instructions with exit 0 and an old mapping are not success")
    func shareNeedsHTTPS() {
        let printed = """
        Serve is not enabled on your tailnet.
        To enable, visit:

                 https://login.tailscale.com/f/serve?node=n1

        HTTPS must be enabled for your tailnet.
        """
        guard case .needsHTTPS(let text) = TailscaleSetup.shareOutcome(exit: 0, timedOut: false, output: printed, configured: true) else {
            Issue.record("expected needsHTTPS"); return
        }
        #expect(text.contains("https://login.tailscale.com"))
        let long = "HTTPS must be enabled. " + String(repeating: "x", count: 2000)
        guard case .needsHTTPS(let cut) = TailscaleSetup.shareOutcome(exit: 0, timedOut: false, output: long, configured: false) else {
            Issue.record("expected needsHTTPS"); return
        }
        #expect(cut.count == 500)
    }

    @Test("CF-207 F4 the enablement link alone, exit 0, old mapping: needs HTTPS")
    func shareLinkOnly() {
        let printed = "\n         https://login.tailscale.com/f/serve?node=n1\n"
        guard case .needsHTTPS = TailscaleSetup.shareOutcome(exit: 0, timedOut: false, output: printed, configured: true) else {
            Issue.record("expected needsHTTPS"); return
        }
    }

    @Test("CF-207 F4 a timed-out serve is a failure, a clean run with the mapping is shared")
    func shareTimeoutAndClean() {
        guard case .failed = TailscaleSetup.shareOutcome(exit: 15, timedOut: true, output: "", configured: true) else {
            Issue.record("expected failed"); return
        }
        #expect(TailscaleSetup.shareOutcome(exit: 0, timedOut: false, output: "Available within your tailnet:\n\nhttps://mac.example.ts.net/\n|-- proxy http://127.0.0.1:47821\n", configured: true) == .shared)
        #expect(TailscaleSetup.shareOutcome(exit: 0, timedOut: false, output: "", configured: false) != .shared)
        #expect(TailscaleSetup.shareOutcome(exit: 1, timedOut: false, output: "error", configured: true) == .failed("error"))
    }

    @Test("CF-207 port parsing for the remote port field")
    func port() {
        #expect(TailscaleSetup.port("47821") == 47821)
        #expect(TailscaleSetup.port(" 8080 ") == 8080)
        #expect(TailscaleSetup.port("0") == nil)
        #expect(TailscaleSetup.port("70000") == nil)
        #expect(TailscaleSetup.port("abc") == nil)
        #expect(TailscaleSetup.port("-5") == nil)
    }
}
