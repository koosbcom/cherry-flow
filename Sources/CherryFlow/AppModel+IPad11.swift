import AppKit
import Darwin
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

/// What a Tailscale command printed and how it ended. `timedOut`: it was stopped after waiting too long.
private struct TailscaleRun: Sendable { var status: Int32; var out: Data; var err: Data; var timedOut: Bool }

/// Runs the Tailscale CLI without a shell. `TAILSCALE_BE_CLI=1` keeps the app bundle's executable from opening the GUI when
/// called from an app started in Finder. A command that waits (Serve can wait for HTTPS to be turned on) is stopped after `limit`.
private func tailscale(_ path: String, _ arguments: [String], limit: Double = 20) async -> TailscaleRun? {
    await Task.detached { runTailscale(path, arguments, limit: limit) }.value
}

/// Blocks until the command ends; only called off the main actor.
private func runTailscale(_ path: String, _ arguments: [String], limit: Double) -> TailscaleRun? {
    let process = Process(), out = Pipe(), err = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    nonisolated(unsafe) var timedOut = false
    let stopper = DispatchWorkItem { if process.isRunning { timedOut = true; process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: stopper)
    // Read both pipes at once so neither fills up and blocks the other.
    nonisolated(unsafe) var errData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    stopper.cancel()
    return TailscaleRun(status: process.terminationStatus, out: outData, err: errData, timedOut: timedOut)
}

/// Whether something accepts a TCP connection on 127.0.0.1:`port` within the timeout. Nothing is sent, no redirect is
/// followed and no body is waited for: this is port reachability, not proof that it is CherryAgent.
private func loopbackAccepts(port: Int, timeoutMs: Int32 = 2000) async -> Bool {
    guard TailscaleSetup.port(String(port)) != nil else { return false }
    return await Task.detached { () -> Bool in
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let started = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if started == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&p, 1, timeoutMs) == 1 else { return false }
        var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 else { return false }
        return error == 0
    }.value
}

/// The first line a command printed, for a message.
private func firstLine(_ run: TailscaleRun) -> String? {
    let text = String(decoding: run.err + run.out, as: UTF8.self)
    return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }.map { String($0.prefix(240)) }
}

/// The tab's state. Kept outside AppModel: nothing else in the app reads it.
@MainActor @Observable
final class IPadSetup {
    enum PortState: Equatable { case unknown, checking, answers, silent }

    var cli = TailscaleSetup.CLI.none
    var status: TailscaleSetup.Status?
    /// Why the status could not be read, in plain words.
    var statusProblem: String?
    /// The port result and the port it is for. A result for another port is not shown.
    private(set) var portResult: (port: Int, state: PortState)?
    var devices: [PairedDevice] = []
    var devicesProblem: String?
    /// The pairing string just made, shown once until the tab is left, Done is pressed, or that device is removed.
    private(set) var pairing: (name: String, text: String)?
    var busy = false
    var message: String?

    /// Bumped by each port check; an older check that ends later is dropped.
    @ObservationIgnored private var portCheck = 0
    /// Bumped when the pairing string is dismissed; an Add that answers after that shows nothing.
    @ObservationIgnored private var pairingEpoch = 0

    func portState(for port: Int) -> PortState {
        guard let r = portResult, r.port == port else { return .unknown }
        return r.state
    }

    /// Looks for the CLI, then reads `tailscale status --json`.
    func refresh() async {
        let launcher = TailscaleSetup.standaloneCLI
        let link = try? FileManager.default.destinationOfSymbolicLink(atPath: launcher)
        let script = link == nil ? FileHandle(forReadingAtPath: launcher).flatMap { try? $0.read(upToCount: 4096) } : nil
        cli = TailscaleSetup.findCLI(exists: { FileManager.default.isExecutableFile(atPath: $0) },
                                     launchesApp: { _ in TailscaleSetup.launcherIntoApp(link: link, script: script) })
        guard let path = cli.path else { status = nil; statusProblem = nil; return }
        guard let r = await tailscale(path, ["status", "--json"], limit: 10) else {
            status = nil; statusProblem = String(localized: "Tailscale's command-line tool could not be started.", table: "Settings", bundle: .cherry); return
        }
        status = TailscaleSetup.parseStatus(r.out)
        statusProblem = status == nil ? String(localized: "Tailscale did not answer. Open the Tailscale app and log in.", table: "Settings", bundle: .cherry) : nil
    }

    func checkPort(_ port: Int) async {
        portCheck += 1
        let mine = portCheck
        guard TailscaleSetup.port(String(port)) != nil else { portResult = nil; return }
        portResult = (port, .checking)
        let answers = await loopbackAccepts(port: port)
        guard mine == portCheck else { return }
        portResult = (port, answers ? .answers : .silent)
    }

    /// The port field changed: the old result says nothing about the new port.
    func portEdited() {
        portCheck += 1
        portResult = nil
    }

    /// Needs this Mac's name with a certificate for it (HTTPS on), and confirms Serve took the proxy before saying so.
    func share(port: Int) async {
        // Busy before the first await, so Stop sharing cannot run while this one is still reading the status.
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // Read the status again: HTTPS may have been turned off since the tab loaded.
        await refresh()
        guard let path = cli.path, let s = status, s.running else { message = String(localized: "Tailscale is not running.", table: "Settings", bundle: .cherry); return }
        guard let url = s.serveURL else {
            message = String(localized: "HTTPS is not on for your tailnet yet. Turn on MagicDNS and HTTPS certificates on the admin console's DNS page, then Check again.", table: "Settings", bundle: .cherry)
            return
        }
        guard TailscaleSetup.port(String(port)) != nil else { message = String(localized: "Type a port from 1 to 65535.", table: "Settings", bundle: .cherry); return }
        guard let r = await tailscale(path, TailscaleSetup.serveArguments(port: port)) else {
            message = String(localized: "Sharing did not turn on: tailscale serve could not be started.", table: "Settings", bundle: .cherry)
            await refresh()
            return
        }
        let check = await tailscale(path, ["serve", "status", "--json"], limit: 10)
        let configured = check.map { $0.status == 0 && TailscaleSetup.serveConfigured($0.out, dnsName: s.dnsName, port: port) } ?? false
        let output = String(decoding: r.out + r.err, as: UTF8.self)
        switch TailscaleSetup.shareOutcome(exit: r.status, timedOut: r.timedOut, output: output, configured: configured) {
        case .shared: message = String(localized: "Sharing with iPad at \(url.absoluteString).", table: "Settings", bundle: .cherry)
        case .needsHTTPS(let text): message = String(localized: "Sharing did not turn on: HTTPS is not on for your tailnet. Tailscale said: \(text)", table: "Settings", bundle: .cherry)
        case .failed(let text): message = String(localized: "Sharing did not turn on. \(text)", table: "Settings", bundle: .cherry)
        }
        await refresh()
    }

    func stopSharing() async {
        guard !busy else { return }
        guard let path = cli.path else { message = String(localized: "Tailscale's command-line tool was not found.", table: "Settings", bundle: .cherry); return }
        busy = true
        defer { busy = false }
        let r = await tailscale(path, TailscaleSetup.stopArguments)
        let check = await tailscale(path, ["serve", "status", "--json"], limit: 10)
        let stop = check.map { $0.status == 0 ? TailscaleSetup.serveStop($0.out) : .unknown } ?? .unknown
        switch stop {
        case .stopped: message = String(localized: "Stopped sharing.", table: "Settings", bundle: .cherry)
        case .foreground:
            message = String(localized: "A tailscale serve started without --bg still serves https 443. Stop it with Control-C in the Terminal where it runs.", table: "Settings", bundle: .cherry)
        case .stillOn, .unknown:
            let why = r.flatMap(firstLine) ?? String(localized: "tailscale serve could not be started.", table: "Settings", bundle: .cherry)
            message = String(localized: "Sharing may still be on. \(why)", table: "Settings", bundle: .cherry)
        }
        await refresh()
    }

    // MARK: Devices, through CherryAgent's socket

    func loadDevices(store: CardStore) async {
        guard case .cherry(let socket) = store else { devices = []; devicesProblem = String(localized: "iPads pair with CherryAgent. Switch the card store to Cherry Flow first.", table: "Settings", bundle: .cherry); return }
        let reply = await agent(socket, "GET", "/agent/devices", nil)
        guard let reply, reply.status == 200, let list = try? JSONDecoder().decode([PairedDevice].self, from: reply.data) else {
            devicesProblem = problem(reply); return
        }
        devices = list
        devicesProblem = nil
    }

    func addDevice(name: String, store: CardStore) async {
        guard case .cherry(let socket) = store else { return }
        guard let serve = status, serve.serveURL != nil else { message = String(localized: "Turn on HTTPS for your tailnet first: the iPad needs the https address.", table: "Settings", bundle: .cherry); return }
        let epoch = pairingEpoch
        busy = true
        defer { busy = false }
        let body = try? JSONSerialization.data(withJSONObject: ["name": name])
        let reply = await agent(socket, "POST", "/agent/devices", body)
        struct Added: Decodable { var name: String; var token: String }
        guard let reply, reply.status == 200, let added = try? JSONDecoder().decode(Added.self, from: reply.data),
              let text = TailscaleSetup.pairingString(status: serve, token: added.token) else {
            message = problem(reply); return
        }
        // The tab was left or the string dismissed meanwhile: the device exists, but its string is not shown again.
        if epoch == pairingEpoch { pairing = (added.name, text); message = nil }
        await loadDevices(store: store)
    }

    func removeDevice(_ name: String, store: CardStore) async {
        guard case .cherry(let socket) = store else { return }
        busy = true
        defer { busy = false }
        let body = try? JSONSerialization.data(withJSONObject: ["name": name])
        let reply = await agent(socket, "POST", "/agent/devices/remove", body)
        if reply?.status == 200 {
            if pairing?.name == name { dismissPairing() }
            message = String(localized: "Removed \(name). That iPad can no longer reach this Mac.", table: "Settings", bundle: .cherry)
        } else {
            message = problem(reply)
        }
        await loadDevices(store: store)
    }

    func dismissPairing() {
        pairingEpoch += 1
        pairing = nil
    }

    func copyPairing() {
        guard let text = pairing?.text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        message = String(localized: "Copied. Paste it on the iPad (Universal Clipboard carries it over).", table: "Settings", bundle: .cherry)
    }

    private func agent(_ socket: String, _ method: String, _ target: String, _ body: Data?) async -> (status: Int, data: Data)? {
        var headers = ["Accept": "application/json", "X-Cherry-Client": cherryFlowStoreMarker]
        if method != "GET" { headers["X-Cherry-Author"] = "user"; headers["Content-Type"] = "application/json" }
        let reply = await Web.agent(socket: socket, AgentRequest(method: method, target: target, headers: headers, body: body ?? Data())) // CF-376: through the write gate
        return reply.status.map { ($0, reply.data) }
    }

    private func problem(_ reply: (status: Int, data: Data)?) -> String {
        guard let reply else { return String(localized: "CherryAgent did not answer. Is it running?", table: "AppMessages", bundle: .cherry) }
        if let text = (try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any])?["error"] as? String { return deviceErrorText(text) }
        return String(localized: "CherryAgent answered with error \(reply.status).", table: "AppMessages", bundle: .cherry)
    }
}
