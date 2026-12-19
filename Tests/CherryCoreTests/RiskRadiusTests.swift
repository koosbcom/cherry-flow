import Foundation
import Testing
@testable import CherryCore

// Invented repos written under the temporary folder. The Swift case needs real git for `git grep`.

private func tempRepo(_ name: String) -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("risk-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

private func write(_ text: String, _ path: String, in dir: URL) {
    let u = dir.appendingPathComponent(path)
    try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? text.write(to: u, atomically: true, encoding: .utf8)
}

@discardableResult private func git(_ args: String..., in dir: URL) -> CommandResult { ProcessRunner().run(["git"] + args, in: dir) }

/// `src/util/date.ts` ← `src/a.ts` ← `src/b.ts`, plus `extra` more files in a chain after `b`.
private func dateChain(extra: Int = 0) -> URL {
    let dir = tempRepo("chain")
    write("export const fmt = (d: Date) => d.toISOString()\n", "src/util/date.ts", in: dir)
    write("import { fmt } from './util/date'\nexport const a = fmt\n", "src/a.ts", in: dir)
    write("import { a } from './a'\nexport const b = a\n", "src/b.ts", in: dir)
    var previous = "./b"
    for i in 0..<extra {
        write("import { b } from '\(previous)'\nexport const c\(i) = b\n", "src/c\(i).ts", in: dir)
        previous = "./c\(i)"
    }
    write("import React from 'react'\n", "src/unrelated.tsx", in: dir)
    return dir
}

private let runtimeDate = RiskSignals(kinds: ["src/util/date.ts": .runtime])

/// Every rating the cases below produce, for the reason check.
private func allRatings() throws -> [(String, [String])] {
    var out: [(String, [String])] = []
    let small = riskImporters(changedRuntime: ["src/util/date.ts"], repoDir: dateChain(), runner: ProcessRunner())
    out.append(("chain", blastRadius(signals: runtimeDate, importers: small).why))
    let seven = riskImporters(changedRuntime: ["src/util/date.ts"], repoDir: dateChain(extra: 5), runner: ProcessRunner())
    out.append(("seven", blastRadius(signals: runtimeDate, importers: seven).why))
    out.append(("docs", blastRadius(signals: RiskSignals(kinds: ["README.md": .docs]), importers: [:]).why))
    out.append(("tests", blastRadius(signals: RiskSignals(kinds: ["tests/a.test.ts": .test]), importers: [:]).why))
    out.append(("deps", blastRadius(signals: RiskSignals(kinds: ["pnpm-lock.yaml": .deps]), importers: [:]).why))
    out.append(("unknown", blastRadius(signals: RiskSignals(kinds: ["src/x.go": .runtime]),
                                       importers: ["src/x.go": ImporterCount(direct: 0, total: 0, method: .unknown)]).why))
    let drop = RiskSignals(kinds: ["db/001.sql": .migration], destructiveSql: ["DROP COLUMN: db/001.sql"])
    for reach in MergeReach.allCases { out.append(("drop \(reach)", door(signals: drop, mergeReaches: reach).why)) }
    out.append(("add", door(signals: RiskSignals(kinds: ["db/002.sql": .migration]), mergeReaches: .prod).why))
    out.append(("runtime", door(signals: runtimeDate, mergeReaches: .prod).why))
    out.append(("empty", door(signals: RiskSignals(), mergeReaches: .prod).why))
    out.append(("empty radius", blastRadius(signals: RiskSignals(), importers: [:]).why))
    return out
}

@Suite struct RiskRadiusTests {
    @Test("chain of two importers is small") func chainIsSmall() {
        let importers = riskImporters(changedRuntime: ["src/util/date.ts"], repoDir: dateChain(), runner: ProcessRunner())
        #expect(importers["src/util/date.ts"] == ImporterCount(direct: 1, total: 2, method: .graph))
        let radius = blastRadius(signals: runtimeDate, importers: importers)
        #expect(radius.value == .small)
        #expect(radius.why == ["small: 1 runtime file in src/, 1 direct and 2 total importers"])
    }

    @Test("seven importers is medium") func sevenIsMedium() {
        let importers = riskImporters(changedRuntime: ["src/util/date.ts"], repoDir: dateChain(extra: 5), runner: ProcessRunner())
        #expect(importers["src/util/date.ts"] == ImporterCount(direct: 1, total: 7, method: .graph))
        let radius = blastRadius(signals: runtimeDate, importers: importers)
        #expect(radius.value == .medium)
        #expect(radius.why.first?.hasPrefix("medium:") == true)
        #expect(radius.why.first?.contains("7 total importers") == true)
    }

    @Test("Swift name search is approx") func swiftIsApprox() {
        let dir = tempRepo("swift")
        git("init", "-q", in: dir)
        write("public struct Ledger { public var lines: [Int] = [] }\n", "Sources/Core/Ledger.swift", in: dir)
        write("let book = Ledger()\n", "Sources/Core/Book.swift", in: dir)
        write("import Core\nfunc main() { _ = Ledger() }\n", "Sources/App/Main.swift", in: dir)
        write("let ledgers = 1 // LedgerKit is another word\n", "Sources/App/Other.swift", in: dir)
        git("add", "-A", in: dir)

        let importers = riskImporters(changedRuntime: ["Sources/Core/Ledger.swift"], repoDir: dir, runner: ProcessRunner())
        #expect(importers["Sources/Core/Ledger.swift"] == ImporterCount(direct: 2, total: 2, method: .approx))
        let radius = blastRadius(signals: RiskSignals(kinds: ["Sources/Core/Ledger.swift": .runtime]), importers: importers)
        #expect(radius.value == .small)
        #expect(radius.why.first?.hasPrefix("small:") == true)

        // A short base name or no repo folder is unknown.
        let short = riskImporters(changedRuntime: ["Sources/Core/Map.swift"], repoDir: dir, runner: ProcessRunner())
        #expect(short["Sources/Core/Map.swift"]?.method == .unknown)
        let noRepo = riskImporters(changedRuntime: ["src/util/date.ts"], repoDir: nil, runner: ProcessRunner())
        #expect(noRepo["src/util/date.ts"]?.method == .unknown)
    }

    @Test("docs only is small") func docsOnlyIsSmall() {
        let radius = blastRadius(signals: RiskSignals(kinds: ["README.md": .docs, "docs/setup.md": .docs]), importers: [:])
        #expect(radius.value == .small)
        #expect(radius.why.first?.hasPrefix("small:") == true)
    }

    @Test("DROP COLUMN reaching prod is one-way") func dropProdIsOneWay() {
        let signals = RiskSignals(kinds: ["db/001.sql": .migration], destructiveSql: ["DROP COLUMN: db/001.sql"])
        let rated = door(signals: signals, mergeReaches: .prod)
        #expect(rated.value == .oneWay)
        #expect(rated.why.joined(separator: " ").contains("db/001.sql"))
    }

    @Test("same diff reaching dev is hard to undo") func dropDevIsHardToUndo() {
        let signals = RiskSignals(kinds: ["db/001.sql": .migration], destructiveSql: ["DROP COLUMN: db/001.sql"])
        let dev = door(signals: signals, mergeReaches: .dev)
        #expect(dev.value == .hardToUndo)
        #expect(dev.why.joined(separator: " ").contains("but the merge reaches dev only"))
        let nothing = door(signals: signals, mergeReaches: .nothing)
        #expect(nothing.value == .hardToUndo)
        #expect(nothing.why.joined(separator: " ").contains("but the merge reaches nothing only"))
    }

    @Test("additive migration is hard to undo") func additiveMigration() {
        let rated = door(signals: RiskSignals(kinds: ["db/002.sql": .migration]), mergeReaches: .prod)
        #expect(rated.value == .hardToUndo)
        #expect(rated.why.joined(separator: " ").contains("db/002.sql"))
    }

    @Test("runtime change is two-way") func runtimeIsTwoWay() {
        let rated = door(signals: runtimeDate, mergeReaches: .prod)
        #expect(rated.value == .twoWay)
        #expect(rated.why == ["two-way: no migration, schema, dependency, infra, release or data-deleting change found; a revert undoes it"])
    }

    @Test("large radius names the file") func largeNamesFile() {
        let radius = blastRadius(signals: RiskSignals(kinds: ["pnpm-lock.yaml": .deps, "src/a.ts": .runtime]), importers: [:])
        #expect(radius.value == .large)
        #expect(radius.why == ["large: changes pnpm-lock.yaml (dependencies)"])
        #expect(blastRadius(signals: RiskSignals(kinds: ["tsconfig.json": .runtime]), importers: [:]).value == .large)
        let folders = RiskSignals(kinds: ["a/x.ts": .runtime, "b/x.ts": .runtime, "c/x.ts": .runtime, "d/x.ts": .runtime])
        #expect(blastRadius(signals: folders, importers: [:]).value == .large)
    }

    @Test("Python imports resolve on disk") func pythonGraph() {
        let dir = tempRepo("py")
        write("def total(x):\n    return x\n", "app/money/ledger.py", in: dir)
        write("", "app/money/__init__.py", in: dir)
        write("from app.money.ledger import total\n", "app/report.py", in: dir)
        write("import app.report\n", "app/cli.py", in: dir)
        write("from .ledger import total\n", "app/money/tax.py", in: dir)
        let importers = riskImporters(changedRuntime: ["app/money/ledger.py"], repoDir: dir, runner: ProcessRunner())
        #expect(importers["app/money/ledger.py"] == ImporterCount(direct: 2, total: 3, method: .graph))
    }

    @Test("every rating has a reason") func everyRatingHasAReason() throws {
        for (name, why) in try allRatings() {
            #expect(!why.isEmpty, "\(name) has no reason")
            #expect(why.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty }, "\(name) has an empty reason")
        }
    }

    @Test("2,000-file repo under 2 s") func twoThousandFiles() {
        let dir = tempRepo("big")
        var changed: [String] = []
        for i in 0..<2000 {
            let folder = "pkg\(i % 20)"
            let body = i < 10 ? "export const v\(i) = \(i)\n"
                : "import { v\(i % 10) } from '../pkg\((i % 10) % 20)/m\(i % 10)'\nimport x from 'lodash'\nexport const v\(i) = v\(i % 10)\n"
            write(body, "\(folder)/m\(i).js", in: dir)
            if i < 10 { changed.append("\(folder)/m\(i).js") }
        }
        let clock = ContinuousClock()
        var importers: [String: ImporterCount] = [:]
        let took = clock.measure {
            importers = riskImporters(changedRuntime: changed, repoDir: dir, runner: ProcessRunner())
        }
        #expect(took < .seconds(2), "took \(took)")
        #expect(importers.count == 10)
        #expect(importers["pkg0/m0.js"] == ImporterCount(direct: 199, total: 199, method: .graph))
    }
}
