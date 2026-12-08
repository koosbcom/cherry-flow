// Prints what Cherry Flow reads from a dispatcher folder, to compare with the live system. Reads only.
import CherryCore
import Foundation

guard CommandLine.arguments.count == 3, let now = Double(CommandLine.arguments[2]) else {
    print("usage: cherry-inspect <dispatcher folder> <now, in seconds since 1970>")
    exit(2)
}
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let cards = try loadState(Data(contentsOf: folder.appendingPathComponent("state.json")))
let events = loadEvents(try Data(contentsOf: folder.appendingPathComponent("events.jsonl")))

print("cards \(cards.count)")
for (phase, n) in Dictionary(grouping: cards.values, by: { "\($0.phase)" }).mapValues(\.count).sorted(by: { $0.key < $1.key }) { print("phase \(phase) \(n)") }
print("phase changes \(events.count)")
if let c = cycleTime(events, only: nil, now: Date(timeIntervalSince1970: now)) {
    print(String(format: "finished %d median %.1f agents %.1f you %.1f", c.tasks, c.median / 60, c.agents / 60, c.you / 60))
} else { print("finished 0") }
