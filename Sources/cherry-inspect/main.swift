// Prints what Cherry Flow reads from the data folder (or a dispatcher folder given), to compare with the live system. Reads only.
import CherryCore
import Foundation

// CF-386: the folder is optional; without it, the data folder in Application Support.
let given = Array(CommandLine.arguments.dropFirst())
guard (1...2).contains(given.count), let now = Double(given[given.count - 1]) else {
    print("usage: cherry-inspect [folder] <now, in seconds since 1970>")
    exit(2)
}
let home = ProcessInfo.processInfo.environment["HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
let folder = given.count == 2 ? URL(fileURLWithPath: given[0]) : cherryDataFolder(home: home)
let snapshot = try readDispatcherSnapshot(dispatcherReadFiles(data: folder, legacy: nil, mode: nil))
let cards = snapshot.data.cards
let events = snapshot.data.events

print("cards \(cards.count)")
for (phase, n) in Dictionary(grouping: cards.values, by: { "\($0.phase)" }).mapValues(\.count).sorted(by: { $0.key < $1.key }) { print("phase \(phase) \(n)") }
print("phase changes \(events.count)")
if let c = cycleTime(events, only: nil, now: Date(timeIntervalSince1970: now)) {
    print(String(format: "finished %d median %.1f agents %.1f you %.1f", c.tasks, c.median / 60, c.agents / 60, c.you / 60))
} else { print("finished 0") }
