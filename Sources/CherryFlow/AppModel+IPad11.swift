import AppKit
import Foundation
import CherryCore

// CF-207: Settings ▸ iPad. Finds the Tailscale CLI, reads its status, turns `tailscale serve` on or off in front of
// CherryAgent's loopback port, checks that port answers, and adds or removes iPads through CherryAgent's socket.
// The app never edits the CherryAgent LaunchAgent or runs launchctl: when the port is silent it shows the line to add.

/// UserDefaults key for the loopback port CherryAgent's remote listener uses.
enum IPadKeys {
    static let port = "iPadAgentPort"
    static let defaultPort = 47821
}

/// One paired iPad as `GET agent/devices` lists it. The token is never in a list.
struct PairedDevice: Identifiable, Equatable, Decodable {
    var name: String
    var created: String
    var lastSeen: String?
    var id: String { name }
}

/// The tab's state. Kept outside AppModel: nothing else in the app reads it.
@MainActor @Observable
final class IPadSetup {
    enum PortState: Equatable { case unknown, checking, answers, silent }

    var cli = TailscaleSetup.CLI.none
    var status: TailscaleSetup.Status?
    /// Why the status could not be read, in plain words.
    var statusProblem: String?
    var port: PortState = .unknown
    var devices: [PairedDevice] = []
    var devicesProblem: String?
    /// The pairing string just made, shown once until the tab is left or Done is pressed.
    var pairing: (name: String, text: String)?
    var busy = false
    var message: String?

    /// Looks for the CLI, then reads `tailscale status --json`.
    func refresh() async {
        cli = TailscaleSetup.findCLI { FileManager.default.isExecutableFile(atPath: $0) }
        guard let path = cli.path else { status = nil; statusProblem = nil; return }
        do {
            let out = try await run(path, ["status", "--json"])
            status = TailscaleSetup.parseStatus(Data(out.utf8))
            statusProblem = status == nil ? "Tailscale's status could not be understood." : nil
        } catch {
            status = nil
            statusProblem = "Tailscale did not answer. Open the Tailscale app and log in."
        }
    }

    /// Any HTTP answer counts, a 401 included: the point is that something listens on 127.0.0.1:<port>.
    func checkPort(_ port: Int) async {
        self.port = .checking
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
        request.timeoutInterval = 3
        let session = URLSession(configuration: .ephemeral)
        let answered = (try? await session.data(for: request))?.1 is HTTPURLResponse
        self.port = answered ? .answers : .silent
    }

    func share(port: Int) async { await serve(TailscaleSetup.serveArguments(port: port), done: "Sharing with iPad over HTTPS.") }
    func stopSharing() async { await serve(TailscaleSetup.stopArguments, done: "Stopped sharing.") }

    private func serve(_ arguments: [String], done: String) async {
        guard let path = cli.path else { message = "Tailscale's command-line tool was not found."; return }
        busy = true
        defer { busy = false }
        do { _ = try await run(path, arguments); message = done } catch {
            message = "tailscale serve failed. Check that HTTPS is on for your tailnet in the admin console."
        }
        await refresh()
    }

    // MARK: Devices, through CherryAgent's socket

    func loadDevices(store: CardStore) async {
        guard case .cherry(let socket) = store else { devices = []; devicesProblem = "iPads pair with CherryAgent. Switch the card store to Cherry Flow first."; return }
        let reply = await agent(socket, "GET", "/agent/devices", nil)
        guard let reply, reply.status == 200, let list = try? JSONDecoder().decode([PairedDevice].self, from: reply.data) else {
            devicesProblem = problem(reply); return
        }
        devices = list
        devicesProblem = nil
    }

    func addDevice(name: String, store: CardStore) async {
        guard case .cherry(let socket) = store else { return }
        guard let serve = status, serve.serveURL != nil else { message = "Turn on HTTPS for your tailnet first: the iPad needs the https address."; return }
        busy = true
        defer { busy = false }
        let body = try? JSONSerialization.data(withJSONObject: ["name": name])
        let reply = await agent(socket, "POST", "/agent/devices", body)
        struct Added: Decodable { var name: String; var token: String }
        guard let reply, reply.status == 200, let added = try? JSONDecoder().decode(Added.self, from: reply.data),
              let text = TailscaleSetup.pairingString(status: serve, token: added.token) else {
            message = problem(reply); return
        }
        pairing = (added.name, text)
        message = nil
        await loadDevices(store: store)
    }

    func removeDevice(_ name: String, store: CardStore) async {
        guard case .cherry(let socket) = store else { return }
        busy = true
        defer { busy = false }
        let body = try? JSONSerialization.data(withJSONObject: ["name": name])
        let reply = await agent(socket, "POST", "/agent/devices/remove", body)
        message = reply?.status == 200 ? "Removed \(name). That iPad can no longer reach this Mac." : problem(reply)
        await loadDevices(store: store)
    }

    func copyPairing() {
        guard let text = pairing?.text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        message = "Copied. Paste it on the iPad (Universal Clipboard carries it over)."
    }

    private func agent(_ socket: String, _ method: String, _ target: String, _ body: Data?) async -> (status: Int, data: Data)? {
        var headers = ["Accept": "application/json", "X-Cherry-Client": cherryFlowStoreMarker]
        if method != "GET" { headers["X-Cherry-Author"] = "user"; headers["Content-Type"] = "application/json" }
        let h = headers
        return await Task.detached { agentHTTP(socket: socket, method: method, target: target, headers: h, body: body, timeout: 20) }.value
    }

    private func problem(_ reply: (status: Int, data: Data)?) -> String {
        guard let reply else { return "CherryAgent did not answer. Is it running?" }
        if let text = (try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any])?["error"] as? String { return text }
        return "CherryAgent answered with error \(reply.status)."
    }
}
