// The risk CLI the dispatcher calls: one JSON object on stdout. Exit 0 even when a PR is not eligible,
// 2 with the usage on stderr for a wrong argument, 1 with {"error":"…"} for an internal error.
// gh, git and the judge are found on this process's PATH, so a fake gh first on PATH wins (the e2e relies on it),
// and CHERRY_RISK_CLAUDE reaches the judge through the process environment.
import CherryCore
import Foundation

func emit<T: Encodable>(_ value: T) -> Never {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    do {
        FileHandle.standardOutput.write(try encoder.encode(value) + Data("\n".utf8))
        exit(0)
    } catch {
        fail("could not write the answer: \(error)")
    }
}

func fail(_ message: String) -> Never {
    let data = (try? JSONEncoder().encode(["error": message])) ?? Data("{\"error\":\"internal error\"}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
    exit(1)
}

struct Notices: Encodable { var notices: [RevertNotice] }

let command: RiskCommand
switch parseRiskCommand(Array(CommandLine.arguments.dropFirst())) {
case .success(let c): command = c
case .failure(let usage):
    FileHandle.standardError.write(Data("cherry-risk: \(usage.description)\n".utf8))
    exit(2)
}

let runner = ProcessRunner()
let clock: @Sendable () -> Date = { Date() }
switch command {
case .evaluate(let req):
    emit(await riskRefresh(req, runner: runner, clock: clock,
                           sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }))
case .merged(let dir, let card, let prURL, let head, let mergeSha):
    emit(await riskMerged(dir: dir, card: card, prURL: prURL, head: head, mergeSha: mergeSha,
                          runner: runner, clock: clock))
case .scanReverts(let dir):
    emit(Notices(notices: await riskScanReverts(dir: dir, runner: runner, clock: clock)))
}
