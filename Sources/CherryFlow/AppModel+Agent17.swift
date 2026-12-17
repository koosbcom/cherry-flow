import CherryCore
import Foundation

// CF-376: Settings ▸ Agent. Whether the background agent is installed and which version it runs, the installer inside the app,
// and the state AgentWriteGate refuses writes by. The tick reads /health every 10 s; a refused write updates it at once.

struct AgentPanel17: Equatable {
    /// Nil until the first check.
    var state: AgentVersionState?
    /// The version /health reported, when it answered.
    var agentVersion: String?
    var installed = false
    var busy = false
    /// The last lines of the last install or uninstall, and whether it failed.
    var output = ""
    var failed = false
    /// Bumped by every change of state and version, so a check that started before it is dropped instead of overwriting it.
    var epoch = 0
}

extension AppModel {
    /// The socket of the agent the app writes to: the dispatcher's own when it uses Cherry Flow, else the installer's default.
    var agentSocket17: String {
        if case .cherry(let socket) = store { return socket }
        return agentDefaultSocket17
    }

    /// Where `cherry-agent install` puts the agent's socket.
    var agentDefaultSocket17: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Cherry Flow/agent.sock").path
    }

    /// State and version together, from a check or a refused write.
    func applyAgentState(_ state: AgentVersionState, version: String?) {
        agent17.epoch += 1
        if agent17.state != state { agent17.state = state }
        if agent17.agentVersion != version { agent17.agentVersion = version }
    }

    /// A refused write: the agent's version is in the state it was refused with.
    func agentRefusedWrite(_ state: AgentVersionState) {
        guard case .mismatch(_, let agent) = state else { return }
        applyAgentState(state, version: agent)
    }

    /// The warning shown while writes are refused, nil otherwise.
    var agentMismatch17: String? {
        guard case .mismatch(let app, let agent) = agent17.state else { return nil }
        return agentMismatchText(app: app, agent: agent)
    }

    func checkAgentVersion() async {
        guard !sample else { return }
        let socket = agentSocket17, started = agent17.epoch
        let (state, version) = await Task.detached { () -> (AgentVersionState, String?) in
            let gate = AgentWriteGate(socket: socket, timeout: 5)
            let state = gate.versionState()
            if case .mismatch(_, let agent) = state { return (state, agent) }
            return (state, state == .match ? appVersion : nil)
        }.value
        let installed = FileManager.default.fileExists(atPath: launchAgentPlist(label: agentLabel, home: FileManager.default.homeDirectoryForCurrentUser))
        if agent17.installed != installed { agent17.installed = installed }
        guard agent17.epoch == started else { return } // something newer was applied while this check ran
        applyAgentState(state, version: version)
    }

    /// Runs the cherry-agent inside this app with `install` or `uninstall`, then checks the agent again.
    func runAgentInstaller(_ command: String) async {
        guard !sample, !agent17.busy else { return }
        guard let binary = Bundle.main.url(forAuxiliaryExecutable: "cherry-agent") else {
            agent17.output = String(localized: "The cherry-agent program is missing from the app. Rebuild it with scripts/build-app.sh.", table: "Agent", bundle: .cherry)
            agent17.failed = true
            return
        }
        agent17.busy = true
        defer { agent17.busy = false }
        let result = await Task.detached { () -> (Int32, String) in
            let process = Process(), out = Pipe()
            process.executableURL = binary
            process.arguments = [command]
            process.standardOutput = out
            process.standardError = out
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch { return (-1, "\(error.localizedDescription)") }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
        agent17.failed = result.0 != 0
        let summary = agentInstallSummary(result.1)
        agent17.output = summary.isEmpty
            ? (result.0 == 0 ? String(localized: "Done.", table: "Agent", bundle: .cherry) : String(localized: "cherry-agent stopped with status \(Int(result.0)).", table: "Agent", bundle: .cherry))
            : summary
        await checkAgentVersion()
    }

    /// `--sample --agent-mismatch`: the Agent tab and the sidebar warning with an older agent, for screenshots. No socket is read.
    func sampleAgent17() {
        guard sample, CommandLine.arguments.contains("--agent-mismatch") else { return }
        agent17 = AgentPanel17(state: .mismatch(app: appVersion, agent: "0.0.9"), agentVersion: "0.0.9", installed: true)
    }
}
