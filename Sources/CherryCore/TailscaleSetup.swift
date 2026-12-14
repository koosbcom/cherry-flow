import Foundation

/// CF-207: what the Mac's Settings ▸ iPad tab needs from Tailscale, without running anything. The app runs the commands.
/// The App Store build and the standalone build each ship their own CLI; neither is assumed to be on PATH, and having both
/// installed can break the network extension, so that case is a warning rather than a pick.
public enum TailscaleSetup {
    public static let appStoreCLI = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    public static let standaloneCLI = "/usr/local/bin/tailscale"
    /// The admin console page where MagicDNS and HTTPS certificates are turned on.
    public static let adminDNSPage = URL(string: "https://login.tailscale.com/admin/dns")!

    public enum CLI: Equatable, Sendable {
        case found(String), both, none

        /// The CLI to run; nil when none or both are installed.
        public var path: String? { if case .found(let p) = self { return p } else { return nil } }
    }

    /// `launchesApp` says whether the standalone path only starts the app bundle's executable: the standalone package ships the
    /// app bundle too, and its CLI integration adds a launcher at `/usr/local/bin/tailscale`. That is one install, not two;
    /// the app's executable is then the one to run. Both paths as separate programs (say an open-source `tailscaled` build next
    /// to the app) is `.both`.
    public static func findCLI(exists: (String) -> Bool, launchesApp: (String) -> Bool = { _ in false }) -> CLI {
        switch (exists(appStoreCLI), exists(standaloneCLI)) {
        case (true, true): return launchesApp(standaloneCLI) ? .found(appStoreCLI) : .both
        case (true, false): return .found(appStoreCLI)
        case (false, true): return .found(standaloneCLI)
        case (false, false): return .none
        }
    }

    /// Whether a launcher at the standalone path starts the app bundle's executable: a symlink into the bundle, or a small
    /// script that names it. `link` is the symlink's target, nil when the file is not a link; `script` is the file's first bytes.
    public static func launcherIntoApp(link: String?, script: Data?) -> Bool {
        let bundle = "/Applications/Tailscale.app/"
        if let link { return link.hasPrefix(bundle) }
        guard let script, script.starts(with: Data("#!".utf8)) else { return false }
        return String(decoding: script, as: UTF8.self).contains(bundle)
    }

    public struct Status: Equatable, Sendable {
        public var running: Bool
        /// The Mac's tailnet name, without the trailing dot. Empty when logged out.
        public var dnsName: String
        public var magicDNS: Bool
        /// Names Tailscale can get a certificate for; empty until HTTPS is on in the admin console.
        public var certDomains: [String]

        public init(running: Bool, dnsName: String, magicDNS: Bool, certDomains: [String]) {
            self.running = running; self.dnsName = dnsName; self.magicDNS = magicDNS; self.certDomains = certDomains
        }

        /// The address Serve answers on, once there is a certificate name for it.
        public var serveURL: URL? {
            // This Mac's own name, and only when Tailscale can get a certificate for it.
            guard !dnsName.isEmpty, certDomains.contains(dnsName) else { return nil }
            return URL(string: "https://\(dnsName)")
        }
    }

    /// From `tailscale status --json`. Nil when it is not that JSON.
    public static func parseStatus(_ json: Data) -> Status? {
        struct S: Decodable {
            struct Me: Decodable { var DNSName: String? }
            struct Net: Decodable { var MagicDNSEnabled: Bool? }
            var BackendState: String?
            var `Self`: Me?
            var CurrentTailnet: Net?
            var CertDomains: [String]?
        }
        guard let s = try? JSONDecoder().decode(S.self, from: json), s.BackendState != nil else { return nil }
        var name = s.Self?.DNSName ?? ""
        while name.hasSuffix(".") { name.removeLast() }
        return Status(running: s.BackendState == "Running", dnsName: name, magicDNS: s.CurrentTailnet?.MagicDNSEnabled ?? false,
                      certDomains: (s.CertDomains ?? []).filter { !$0.isEmpty })
    }

    /// Serve in the background on 443, in front of CherryAgent on the loopback port.
    public static func serveArguments(port: Int) -> [String] { ["serve", "--bg", "--https=443", "http://127.0.0.1:\(port)"] }
    public static let stopArguments = ["serve", "--https=443", "off"]

    /// The parts of `tailscale serve status --json` (ipn.ServeConfig) the tab reads. `Foreground` holds the configs of
    /// `tailscale serve` runs without --bg, by session.
    private struct ServeConfig: Decodable {
        init() {}
        struct TCPPort: Decodable { var HTTPS: Bool?; var HTTP: Bool? }
        struct WebHost: Decodable { struct Handler: Decodable { var Proxy: String? }; var Handlers: [String: Handler]? }
        var TCP: [String: TCPPort]?
        var Web: [String: WebHost]?
        var Foreground: [String: ServeConfig]?

        /// Anything listening on 443 in this config: a TCP entry or a web host on :443.
        var uses443: Bool { TCP?["443"] != nil || (self.Web ?? [:]).keys.contains { $0.hasSuffix(":443") } }
    }

    private static func serveConfig(_ json: Data) -> ServeConfig? {
        let text = String(decoding: json, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return ServeConfig() }
        return try? JSONDecoder().decode(ServeConfig.self, from: json)
    }

    /// From `tailscale serve status --json`: true when the background config serves 443 as HTTPS and proxies `/` on this
    /// Mac's name to the loopback port. A 443 left as plain HTTP is not success, even with the same proxy.
    public static func serveConfigured(_ json: Data, dnsName: String, port: Int) -> Bool {
        guard !dnsName.isEmpty, let c = serveConfig(json), c.TCP?["443"]?.HTTPS == true else { return false }
        let target = "http://127.0.0.1:\(port)"
        return c.Web?["\(dnsName):443"]?.Handlers?["/"]?.Proxy.map { $0 == target || $0 == target + "/" } ?? false
    }

    public enum ServeStop: Equatable, Sendable {
        /// Nothing listens on 443 any more.
        case stopped
        /// The background config still uses 443.
        case stillOn
        /// A `tailscale serve` without --bg, running in some Terminal, still uses 443. Only stopping that run ends it.
        case foreground
        /// The status could not be read.
        case unknown
    }

    /// From `tailscale serve status --json` after `serve --https=443 off`. Empty output counts as nothing served.
    public static func serveStop(_ json: Data) -> ServeStop {
        guard let c = serveConfig(json) else { return .unknown }
        if c.uses443 { return .stillOn }
        if (c.Foreground ?? [:]).values.contains(where: { $0.uses443 }) { return .foreground }
        return .stopped
    }

    /// The line that goes in the CherryAgent LaunchAgent's ProgramArguments when the port does not answer (spec step 3b).
    public static func remotePortLine(port: Int) -> String { "--remote-port \(port)" }

    /// The pairing string for one device: the Serve address and that device's token. Nil without an HTTPS address.
    public static func pairingString(status: Status, token: String) -> String? {
        guard let url = status.serveURL, !token.isEmpty else { return nil }
        return Pairing.encode(url: url, token: token)
    }

    public enum ShareOutcome: Equatable, Sendable {
        case shared
        /// Serve printed how to turn on HTTPS (it can do so and still exit zero). The text is what it printed, trimmed.
        case needsHTTPS(String)
        case failed(String)
    }

    /// What a `tailscale serve --bg --https=443 …` run came to. Instructions to turn on HTTPS, or a run that was stopped for
    /// taking too long, are failures whatever the exit code and whatever `serve status` shows (an older mapping can remain).
    /// `configured` is `serveConfigured` read right after the run.
    public static func shareOutcome(exit: Int32, timedOut: Bool, output: String, configured: Bool) -> ShareOutcome {
        let text = String(output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        // The enablement link can come without the instructions around it; either one means HTTPS is not on.
        if output.lowercased().contains("login.tailscale.com") || (output.contains("HTTPS") && output.lowercased().contains("enable")) {
            return .needsHTTPS(text)
        }
        if timedOut { return .failed(text.isEmpty ? coreText("tailscale serve waited for something and was stopped.", table: "Settings") : text) }
        if exit == 0 && configured { return .shared }
        return .failed(text.isEmpty ? coreText("tailscale serve did not set up the proxy.", table: "Settings") : text)
    }

    /// A TCP port typed in a field, 1–65535.
    public static func port(_ text: String) -> Int? {
        guard let n = Int(text.trimmingCharacters(in: .whitespaces)), (1...65535).contains(n) else { return nil }
        return n
    }
}
